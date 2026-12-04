// Package audio contains the CGO-free shared desktop audio decoder.
package audio

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
)

const (
	SampleRate = 48000
	Channels   = 2
	Bits       = 16
)

type Decoder struct {
	mu      sync.Mutex
	ffmpeg  string
	backend string
}

func NewDecoder() *Decoder {
	d := &Decoder{}
	d.ffmpeg = findFFmpeg()
	if d.ffmpeg != "" {
		d.backend = "ffmpeg"
	} else {
		d.backend = "unavailable"
	}
	return d
}

func (d *Decoder) Backend() string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.backend
}

// Decode returns interleaved 48 kHz signed little-endian stereo PCM.
// Already-decoded scrcpy frames can be passed through with pcm=true.
func (d *Decoder) Decode(ctx context.Context, frame []byte, pcm bool) ([]byte, error) {
	if pcm {
		if len(frame)%4 != 0 {
			return nil, errors.New("pcm audio frame is not stereo s16le")
		}
		return append([]byte(nil), frame...), nil
	}
	d.mu.Lock()
	ffmpeg := d.ffmpeg
	d.mu.Unlock()
	if ffmpeg == "" {
		return nil, errors.New("AAC-ELD decoder unavailable: ffmpeg not found")
	}
	var lastErr error
	for _, format := range []string{"adts", "aac", "latm"} {
		args := []string{"-hide_banner", "-loglevel", "error", "-f", format, "-i", "pipe:0", "-f", "s16le", "-ar", fmt.Sprint(SampleRate), "-ac", fmt.Sprint(Channels), "pipe:1"}
		cmd := exec.CommandContext(ctx, ffmpeg, args...)
		cmd.Stdin = bytes.NewReader(frame)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		out, err := cmd.Output()
		if err == nil && len(out)%4 == 0 && len(out) > 0 {
			return out, nil
		}
		if err != nil {
			lastErr = fmt.Errorf("ffmpeg %s: %w: %s", format, err, stderr.String())
		}
	}
	if lastErr == nil {
		lastErr = errors.New("ffmpeg produced no PCM")
	}
	return nil, lastErr
}

func findFFmpeg() string {
	if p := os.Getenv("LOOPCTRL_FFMPEG"); p != "" && executable(p) {
		return p
	}
	for _, p := range []string{
		"/Volumes/SanDisk/Developer/Tools/ffmpeg/ffmpeg",
		"/opt/homebrew/bin/ffmpeg",
		"/usr/local/bin/ffmpeg",
		"ffmpeg",
	} {
		if executable(p) {
			return p
		}
	}
	if runtime.GOOS == "windows" {
		if p, err := exec.LookPath("ffmpeg.exe"); err == nil {
			return p
		}
	}
	return ""
}

func executable(path string) bool {
	if filepath.Base(path) == path {
		_, err := exec.LookPath(path)
		return err == nil
	}
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular() && st.Mode()&0111 != 0
}
