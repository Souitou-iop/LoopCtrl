package video

import (
	"bytes"
	"context"
	"image"
	"image/color"
	"image/jpeg"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

func TestAnnexBConversionAVCCAndHEVC(t *testing.T) {
	// avcC: 4-byte NAL length, 1 SPS (0x67, 0x42), 1 PPS (0x68, 0xce)
	avcC := []byte{1, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0, 2, 0x67, 0x42, 1, 0, 2, 0x68, 0xce}
	params, nLen, err := ParseAVCC(avcC)
	if err != nil {
		t.Fatal(err)
	}
	if nLen != 4 || len(params) != 2 {
		t.Fatalf("unexpected ParseAVCC output: nLen=%d params=%d", nLen, len(params))
	}

	frame := []byte{0, 0, 0, 4, 0x65, 0x88, 0x84, 0x21}
	annex, err := ToAnnexB(params, nLen, frame, true)
	if err != nil {
		t.Fatal(err)
	}
	want := []byte{
		0, 0, 0, 1, 0x67, 0x42,
		0, 0, 0, 1, 0x68, 0xce,
		0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21,
	}
	if !bytes.Equal(annex, want) {
		t.Fatalf("annex mismatch:\ngot:  %x\nwant: %x", annex, want)
	}

	// HEVC hvcC header + 1 VPS array
	hvcC := []byte{
		1, 1, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0x5d, 0xf0, 0, 0xfc, 0xfd, 0xf8, 0xf8, 0, 0, 0x0f,
		1,          // numOfArrays = 1
		32, 0, 1,   // type=32 (VPS), numNalus=1
		0, 3, 0x40, 0x01, 0x0c,
	}
	hParams, hnLen, err := ParseHVCC(hvcC)
	if err != nil {
		t.Fatal(err)
	}
	if hnLen != 4 || len(hParams) != 1 {
		t.Fatalf("unexpected ParseHVCC output: nLen=%d params=%d", hnLen, len(hParams))
	}

	// Out-of-bounds NALU length must return clean error instead of panicking.
	if _, err := ToAnnexB(nil, 4, []byte{0, 0, 0, 99, 0x65}, false); err == nil {
		t.Fatal("expected error for malformed NALU length")
	}
}

type mockStream struct {
	ch chan driver.StreamEvent
}

func (m *mockStream) Events() <-chan driver.StreamEvent        { return m.ch }
func (m *mockStream) RequestKeyFrame(_ context.Context) error { return nil }
func (m *mockStream) Close() error                            { return nil }

func TestPlayerSnapshotFallbackAndClose(t *testing.T) {
	img := image.NewRGBA(image.Rect(0, 0, 32, 48))
	img.Set(0, 0, color.RGBA{R: 12, G: 120, B: 240, A: 255})
	var jpegBuf bytes.Buffer
	if err := jpeg.Encode(&jpegBuf, img, nil); err != nil {
		t.Fatal(err)
	}

	ch := make(chan driver.StreamEvent, 4)
	var frames atomic.Int32
	pl := Start(context.Background(), PlayerOptions{
		Stream: &mockStream{ch: ch},
		FallbackSnapshot: func(context.Context) ([]byte, error) {
			return jpegBuf.Bytes(), nil
		},
		FallbackPoll: 50 * time.Millisecond,
		OnFrame:      func() { frames.Add(1) },
	})
	defer pl.Close()

	// Send non-decodable stream config/frame -> falls back cleanly to JPEG snapshot.
	ch <- driver.StreamEvent{Config: &driver.StreamConfig{Codec: "h264", Width: 32, Height: 48, Description: []byte{1, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0, 2, 0x67, 0x42, 1, 0, 2, 0x68, 0xce}}}
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: true, Data: []byte{0, 0, 0, 2, 0x65, 0x00}}}

	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && frames.Load() == 0 {
		time.Sleep(15 * time.Millisecond)
	}
	latest := pl.Latest()
	if latest.Seq == 0 || latest.Width != 32 || latest.Height != 48 || latest.Image == nil {
		t.Fatalf("expected valid decoded snapshot frame, got %+v", latest)
	}
}
