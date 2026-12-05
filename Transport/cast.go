package main

import (
	"encoding/json"
	"fmt"
	"time"

	"github.com/vishen/go-chromecast/cast"
)

type castPayload map[string]any

func (p castPayload) SetRequestId(id int) { p["requestId"] = id }

// Keep the sender alive for the entire stream and explicitly identify fMP4 HLS.
// A plain media LOAD defaults to MPEG-TS HLS on older Cast receivers.
func castLive(receiver, url string, ready <-chan struct{}, done <-chan struct{}) error {
	select {
	case <-ready:
	case <-done:
		return nil
	}
	conn := cast.NewConnection()
	if err := conn.Start(receiver, 8009); err != nil {
		return err
	}
	defer conn.Close()
	request := 0
	send := func(destination, namespace string, p castPayload) error {
		request++
		p.SetRequestId(request)
		return conn.Send(request, p, "sender-maccast", destination, "urn:x-cast:"+namespace)
	}
	if err := send("receiver-0", "com.google.cast.tp.connection", castPayload{"type": "CONNECT"}); err != nil {
		return err
	}
	if err := send("receiver-0", "com.google.cast.receiver", castPayload{"type": "LAUNCH", "appId": "CC1AD845"}); err != nil {
		return err
	}
	timeout := time.NewTimer(15 * time.Second)
	defer timeout.Stop()
	var transport string
	for transport == "" {
		select {
		case <-done:
			return nil
		case <-timeout.C:
			return fmt.Errorf("Cast receiver launch timed out")
		case msg, ok := <-conn.MsgChan():
			if !ok {
				return fmt.Errorf("Cast connection closed")
			}
			var response struct {
				Type   string `json:"type"`
				Status struct {
					Applications []cast.Application `json:"applications"`
				} `json:"status"`
			}
			json.Unmarshal([]byte(msg.GetPayloadUtf8()), &response)
			if response.Type == "LAUNCH_ERROR" {
				return fmt.Errorf("Cast launch rejected: %s", msg.GetPayloadUtf8())
			}
			for _, app := range response.Status.Applications {
				if app.AppId == "CC1AD845" {
					transport = app.TransportId
				}
			}
		}
	}
	if err := send(transport, "com.google.cast.tp.connection", castPayload{"type": "CONNECT"}); err != nil {
		return err
	}
	media := map[string]any{"contentId": url, "contentType": "application/vnd.apple.mpegurl", "streamType": "LIVE", "hlsSegmentFormat": "FMP4", "hlsVideoSegmentFormat": "FMP4"}
	if err := send(transport, "com.google.cast.media", castPayload{"type": "LOAD", "autoplay": true, "media": media}); err != nil {
		return err
	}
	for {
		select {
		case <-done:
			return nil
		case msg, ok := <-conn.MsgChan():
			if !ok {
				return fmt.Errorf("Cast connection closed")
			}
			var response struct {
				Type   string `json:"type"`
				Status []struct {
					IdleReason  string `json:"idleReason"`
					PlayerState string `json:"playerState"`
				} `json:"status"`
			}
			if json.Unmarshal([]byte(msg.GetPayloadUtf8()), &response) != nil {
				continue
			}
			if response.Type == "LOAD_FAILED" || response.Type == "LOAD_CANCELLED" || response.Type == "INVALID_REQUEST" {
				return fmt.Errorf("Cast load rejected: %s", msg.GetPayloadUtf8())
			}
			for _, status := range response.Status {
				if status.IdleReason == "ERROR" {
					return fmt.Errorf("Cast decoder reported an error")
				}
			}
		}
	}
}
