// MacCast's bounded, video-only HLS bridge. VideoToolbox is the only encoder.
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/AlexxIT/go2rtc/pkg/core"
	"github.com/AlexxIT/go2rtc/pkg/h264"
	"github.com/AlexxIT/go2rtc/pkg/mp4"
	"github.com/pion/rtp"
)

type segment struct {
	id       int
	duration float64
	data     []byte
}
type bridge struct {
	sync.RWMutex
	init      []byte
	segments  []segment
	next      int
	frames    uint64
	bytes     uint64
	lastFrame time.Time
	token     string
	ready     chan struct{}
	readyOnce sync.Once
}

func (b *bridge) serve(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Cache-Control", "no-store")
	if r.Method == "OPTIONS" {
		w.Header().Set("Access-Control-Allow-Methods", "GET, HEAD")
		return
	}
	if r.Method != "GET" && r.Method != "HEAD" {
		w.WriteHeader(405)
		return
	}
	if !strings.HasPrefix(r.URL.Path, "/"+b.token+"/") {
		http.NotFound(w, r)
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/"+b.token+"/")
	b.RLock()
	segments := append([]segment(nil), b.segments...)
	init := b.init
	metrics := map[string]any{"frames": b.frames, "bytes": b.bytes, "segments": len(b.segments), "lastFrame": b.lastFrame}
	b.RUnlock()
	switch {
	case name == "live.m3u8":
		if len(segments) < 3 {
			http.Error(w, "Starting stream", 503)
			return
		}
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		fmt.Fprintf(w, "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MEDIA-SEQUENCE:%d\n#EXT-X-MAP:URI=\"init.mp4\"\n", segments[0].id)
		for _, s := range segments {
			fmt.Fprintf(w, "#EXTINF:%.6f,\n%d.m4s\n", s.duration, s.id)
		}
	case name == "init.mp4":
		w.Header().Set("Content-Type", "video/mp4")
		w.Write(init)
	case strings.HasSuffix(name, ".m4s"):
		id, err := strconv.Atoi(strings.TrimSuffix(name, ".m4s"))
		if err != nil {
			http.NotFound(w, r)
			return
		}
		for _, s := range segments {
			if s.id == id {
				w.Header().Set("Content-Type", "video/mp4")
				w.Write(s.data)
				return
			}
		}
		http.NotFound(w, r)
	case name == "metrics":
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(metrics)
	default:
		http.NotFound(w, r)
	}
}

// stdin records: big-endian uint32 PTS (90kHz), uint32 AVCC byte count, AVCC.
// SPS and PPS precede every IDR. EOF immediately releases all media/listeners.
func (b *bridge) ingest(rd io.Reader) error {
	reader := bufio.NewReader(rd)
	var mux *mp4.Muxer
	var pending []byte
	var start uint32
	var last uint32
	for {
		var header [8]byte
		if _, err := io.ReadFull(reader, header[:]); err != nil {
			return err
		}
		pts := binary.BigEndian.Uint32(header[:4])
		size := binary.BigEndian.Uint32(header[4:])
		if size == 0 || size > 8*1024*1024 {
			return fmt.Errorf("invalid frame size %d", size)
		}
		frame := make([]byte, size)
		if _, err := io.ReadFull(reader, frame); err != nil {
			return err
		}
		key := h264.IsKeyframe(frame)
		if mux == nil {
			var sps, pps []byte
			for i := 0; i+4 <= len(frame); {
				n := int(binary.BigEndian.Uint32(frame[i:]))
				i += 4
				if n < 1 || i+n > len(frame) {
					return fmt.Errorf("invalid AVCC")
				}
				switch frame[i] & 31 {
				case 7:
					sps = frame[i : i+n]
				case 8:
					pps = frame[i : i+n]
				}
				i += n
			}
			if !key || len(sps) == 0 || len(pps) == 0 {
				continue
			}
			codec := &core.Codec{Name: core.CodecH264, ClockRate: 90000, FmtpLine: "packetization-mode=1;sprop-parameter-sets=" + base64.StdEncoding.EncodeToString(sps) + "," + base64.StdEncoding.EncodeToString(pps)}
			mux = &mp4.Muxer{}
			mux.AddTrack(codec)
			init, err := mux.GetInit()
			if err != nil {
				return err
			}
			b.Lock()
			b.init = init
			b.Unlock()
			start = pts
		}
		if key && len(pending) > 0 {
			duration := float64(pts-start) / 90000
			if duration > 1 {
				return fmt.Errorf("keyframe gap %.2fs exceeds HLS segment limit", duration)
			}
			b.Lock()
			b.segments = append(b.segments, segment{b.next, duration, pending})
			b.next++
			if len(b.segments) > 8 {
				b.segments = b.segments[len(b.segments)-8:]
			}
			b.Unlock()
			if b.ready != nil && b.next >= 4 {
				b.readyOnce.Do(func() { close(b.ready) })
			}
			pending = nil
			start = pts
		}
		// Frame timestamps are relative to connection start; the first duration is 1/60s.
		if last == 0 && pts == 0 {
			pts = 1500
		}
		pending = append(pending, mux.GetPayload(0, &rtp.Packet{Header: rtp.Header{Timestamp: pts}, Payload: frame})...)
		last = pts
		if len(pending) > 16*1024*1024 {
			return fmt.Errorf("segment exceeded memory limit")
		}
		b.Lock()
		b.frames++
		b.bytes += uint64(size)
		b.lastFrame = time.Now()
		b.Unlock()
	}
}

func main() {
	receiver := flag.String("receiver", "", "Receiver IPv4 address used to select LAN interface")
	token := flag.String("token", "", "Random session token")
	flag.Parse()
	if net.ParseIP(*receiver) == nil || len(*token) < 32 {
		fmt.Fprintln(os.Stderr, "receiver and random session token required")
		os.Exit(2)
	}
	route, err := net.Dial("udp4", net.JoinHostPort(*receiver, "8009"))
	if err != nil {
		panic(err)
	}
	host := route.LocalAddr().(*net.UDPAddr).IP.String()
	route.Close()
	listener, err := net.Listen("tcp4", net.JoinHostPort(host, "0"))
	if err != nil {
		panic(err)
	}
	b := &bridge{token: *token, ready: make(chan struct{})}
	server := &http.Server{Handler: http.HandlerFunc(b.serve), ReadHeaderTimeout: 3 * time.Second, WriteTimeout: 5 * time.Second, MaxHeaderBytes: 8192}
	go server.Serve(listener)
	url := "http://" + listener.Addr().String() + "/" + *token + "/live.m3u8"
	json.NewEncoder(os.Stdout).Encode(map[string]string{"url": url})
	done := make(chan struct{})
	defer close(done)
	go func() {
		if err := castLive(*receiver, url, b.ready, done); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	}()
	if err = b.ingest(os.Stdin); err != nil && err != io.EOF {
		fmt.Fprintln(os.Stderr, err)
		server.Close()
		os.Exit(1)
	}
	server.Close()
}
