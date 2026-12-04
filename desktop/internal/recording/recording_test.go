package recording

import (
	"bytes"
	"context"
	"encoding/binary"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

type boxInfo struct {
	typ  string
	data []byte
}

func parseBoxes(b []byte) []boxInfo {
	var out []boxInfo
	for len(b) >= 8 {
		sz := int(binary.BigEndian.Uint32(b[:4]))
		if sz < 8 || sz > len(b) {
			break
		}
		typ := string(b[4:8])
		out = append(out, boxInfo{typ: typ, data: b[8:sz]})
		b = b[sz:]
	}
	return out
}

func TestMP4WriterBoxesAVCAndHEVC(t *testing.T) {
	for _, tc := range []struct {
		codec string
		cfg   []byte
	}{
		{"h264", []byte{1, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0, 4, 0x67, 0x42, 0xe0, 0x1e, 1, 0, 2, 0x68, 0xce}},
		{"hevc", []byte{1, 1, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0x5d, 0xf0, 0, 0xfc, 0xfd, 0xf8, 0xf8, 0, 0, 0x0f, 0}},
	} {
		var buf bytes.Buffer
		w := NewWriter(&buf)
		if err := w.WriteInit(tc.codec, 1179, 2556, tc.cfg); err != nil {
			t.Fatalf("%s WriteInit: %v", tc.codec, err)
		}
		sample1 := []byte{0, 0, 0, 4, 0x65, 1, 2, 3}
		sample2 := []byte{0, 0, 0, 4, 0x41, 4, 5, 6}
		if err := w.WriteSample(sample1, 3000, true); err != nil {
			t.Fatal(err)
		}
		if err := w.WriteSample(sample2, 3000, false); err != nil {
			t.Fatal(err)
		}

		top := parseBoxes(buf.Bytes())
		if len(top) != 6 {
			t.Fatalf("%s expected 6 top-level boxes (ftyp,moov,moof,mdat,moof,mdat), got %d", tc.codec, len(top))
		}
		wantTypes := []string{"ftyp", "moov", "moof", "mdat", "moof", "mdat"}
		for i, wt := range wantTypes {
			if top[i].typ != wt {
				t.Fatalf("box %d type=%q, want %q", i, top[i].typ, wt)
			}
		}

		// Verify trun data_offset points to exact start of mdat payload.
		moofRawLen := 8 + len(top[2].data)
		moofSub := parseBoxes(top[2].data)
		if len(moofSub) != 2 || moofSub[0].typ != "mfhd" || moofSub[1].typ != "traf" {
			t.Fatalf("unexpected moof structure: %+v", moofSub)
		}
		trafSub := parseBoxes(moofSub[1].data)
		if len(trafSub) != 3 || trafSub[2].typ != "trun" {
			t.Fatalf("unexpected traf structure")
		}
		// trun fullbox payload: version+flags(4) + sample_count(4) + data_offset(4)
		gotOffset := int(int32(binary.BigEndian.Uint32(trafSub[2].data[8:12])))
		if gotOffset != moofRawLen+8 {
			t.Fatalf("trun data_offset=%d, want %d (moof=%d + 8)", gotOffset, moofRawLen+8, moofRawLen)
		}
		if !bytes.Equal(top[3].data, sample1) {
			t.Fatalf("mdat payload mismatch")
		}
	}
}

type fakeStream struct {
	ch chan driver.StreamEvent
}

func (f *fakeStream) Events() <-chan driver.StreamEvent        { return f.ch }
func (f *fakeStream) RequestKeyFrame(_ context.Context) error { return nil }
func (f *fakeStream) Close() error                            { return nil }

func TestRecorderPrivacyGateWaitsForKeyframeAfterResume(t *testing.T) {
	ch := make(chan driver.StreamEvent)
	var paused atomic.Bool

	outPath := filepath.Join(t.TempDir(), "task.mp4")
	rec, err := Start(context.Background(), Options{
		Path:         outPath,
		Stream:       &fakeStream{ch: ch},
		PrivacyPause: paused.Load,
	})
	if err != nil {
		t.Fatal(err)
	}

	ch <- driver.StreamEvent{Config: &driver.StreamConfig{
		Codec:       "h264",
		Width:       1179,
		Height:      2556,
		Description: []byte{1, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0, 2, 0x67, 0x42, 1, 0, 2, 0x68, 0xce},
	}}
	// Keyframe 1 -> written
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: true, TimestampUS: 100_000, Data: []byte{0, 0, 0, 4, 0x65, 1, 2, 3}}}
	// Barrier guarantees Keyframe 1 finished handleFrame before pausing.
	ch <- driver.StreamEvent{State: &driver.StreamState{}}

	paused.Store(true)
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: false, TimestampUS: 133_000, Data: []byte{0, 0, 0, 4, 0x41, 9, 9, 9}}}
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: true, TimestampUS: 166_000, Data: []byte{0, 0, 0, 4, 0x65, 8, 8, 8}}}
	ch <- driver.StreamEvent{State: &driver.StreamState{}}

	// Unpause -> non-keyframe must still be skipped until next keyframe!
	paused.Store(false)
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: false, TimestampUS: 200_000, Data: []byte{0, 0, 0, 4, 0x41, 7, 7, 7}}}
	// Next keyframe -> resumed cleanly
	ch <- driver.StreamEvent{Frame: &driver.StreamFrame{Keyframe: true, TimestampUS: 233_000, Data: []byte{0, 0, 0, 4, 0x65, 2, 3, 4}}}
	// Final barrier guarantees last frame finished before Stop cancels ctx.
	ch <- driver.StreamEvent{State: &driver.StreamState{}}
	close(ch)

	sum, err := rec.Stop()
	if err != nil {
		t.Fatal(err)
	}
	if sum.FramesWritten != 2 {
		t.Fatalf("expected 2 frames written across privacy gap, got %+v", sum)
	}
	if sum.PausedFrames != 3 {
		t.Fatalf("expected 3 paused/skipped frames, got %+v", sum)
	}
	raw, err := os.ReadFile(outPath)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(raw, []byte{0x41, 9, 9, 9}) || bytes.Contains(raw, []byte{0x65, 8, 8, 8}) || bytes.Contains(raw, []byte{0x41, 7, 7, 7}) {
		t.Fatal("private/pre-keyframe bytes leaked into mp4 recording")
	}
}
