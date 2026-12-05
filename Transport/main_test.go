package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net/http/httptest"
	"strings"
	"testing"
)

func record(pts uint32, nals ...[]byte) []byte {
	var payload bytes.Buffer
	for _, nal := range nals {
		binary.Write(&payload, binary.BigEndian, uint32(len(nal)))
		payload.Write(nal)
	}
	var out bytes.Buffer
	binary.Write(&out, binary.BigEndian, pts)
	binary.Write(&out, binary.BigEndian, uint32(payload.Len()))
	out.Write(payload.Bytes())
	return out.Bytes()
}

func TestHLSImmutableSegmentsAndBoundedRetention(t *testing.T) {
	b := &bridge{token: strings.Repeat("a", 32)}
	var input bytes.Buffer
	sps := []byte{0x67, 0x42, 0x00, 0x0a, 0xf8, 0x41, 0xa2}
	pps := []byte{0x68, 0xce, 0x38, 0x80}
	for i := 0; i < 361; i++ {
		if i%30 == 0 {
			input.Write(record(uint32(i+1)*1500, sps, pps, []byte{0x65, 0x88, 0x80}))
		} else {
			input.Write(record(uint32(i+1)*1500, []byte{0x41, 0x88, 0x80}))
		}
	}
	if err := b.ingest(&input); err != io.EOF {
		t.Fatal(err)
	}
	if len(b.segments) != 8 || b.segments[0].id != 4 || b.frames != 361 {
		t.Fatalf("unexpected retention: %+v frames=%d", b.segments, b.frames)
	}
	for _, s := range b.segments {
		if s.duration != 0.5 {
			t.Fatalf("duration %f", s.duration)
		}
	}
	path := "/" + b.token + "/"
	get := func(name string) *httptest.ResponseRecorder {
		r := httptest.NewRecorder()
		b.serve(r, httptest.NewRequest("GET", path+name, nil))
		return r
	}
	playlist := get("live.m3u8")
	if playlist.Code != 200 || !strings.Contains(playlist.Body.String(), "#EXT-X-MEDIA-SEQUENCE:4") {
		t.Fatal(playlist.Body.String())
	}
	first := get("4.m4s")
	second := get("4.m4s")
	if !bytes.Equal(first.Body.Bytes(), second.Body.Bytes()) || first.Body.Len() == 0 {
		t.Fatal("segments changed on repeated request")
	}
	if get("0.m4s").Code != 404 {
		t.Fatal("evicted segment accessible")
	}
	if get("init.mp4").Body.Len() == 0 {
		t.Fatal("missing codec config")
	}
	bad := httptest.NewRecorder()
	b.serve(bad, httptest.NewRequest("GET", "/wrong/live.m3u8", nil))
	if bad.Code != 404 {
		t.Fatal("invalid session accepted")
	}
}

func TestRejectInvalidRecordSize(t *testing.T) {
	for _, size := range []uint32{0, 9 * 1024 * 1024} {
		var data bytes.Buffer
		binary.Write(&data, binary.BigEndian, uint32(1500))
		binary.Write(&data, binary.BigEndian, size)
		if err := (&bridge{}).ingest(&data); err == nil || err == io.EOF {
			t.Fatal(fmt.Sprintf("accepted size %d", size))
		}
	}
}
