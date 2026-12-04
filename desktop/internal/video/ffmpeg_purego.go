// Package video decodes live phone video streams (H.264/HEVC) using FFmpeg via
// purego when available on the host, with automatic JPEG snapshot fallback when
// FFmpeg is absent or a synthetic test stream is running — all with CGO_ENABLED=0.
package video

import (
	"errors"
	"fmt"
	"image"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
)

// ErrFFmpegUnavailable indicates compatible FFmpeg shared libraries are not present.
var ErrFFmpegUnavailable = errors.New("ffmpeg shared libraries unavailable (using snapshot fallback)")

const (
	ffAVCodecMajor = 63
	ffAVUtilMajor  = 61
	ffSWScaleMajor = 10

	ffFrameData       = 0
	ffFrameLinesize   = 64
	ffFrameWidth      = 104
	ffFrameHeight     = 108
	ffFrameFormat     = 116
	ffFrameBuf        = 184
	ffPacketBuf       = 0
	ffPacketPTS       = 8
	ffPacketDTS       = 16
	ffPacketData      = 24
	ffPacketSize      = 32
	ffPacketFlags     = 40
	ffCtxCodecID      = 24
	ffCtxThreadCount  = 656
	ffCtxHWFramesCtx  = 552
	ffCtxHWDeviceCtx  = 560
	ffCodecID         = 20
	ffPktFlagKey      = 1
	ffLogQuiet        = -8
	ffErrorEOF        = -541478725
	ffSwsFastBilinear = 1
	ffMaxDim          = 16384
)

var ffErrorEAGAIN = func() int32 {
	switch runtime.GOOS {
	case "darwin", "ios", "freebsd", "netbsd", "openbsd":
		return -35
	default:
		return -11
	}
}()

type ffLib struct {
	dirs                         []string
	avutil_version               func() uint32
	av_frame_alloc               func() unsafe.Pointer
	av_frame_free                func(*unsafe.Pointer)
	av_frame_unref               func(unsafe.Pointer)
	av_frame_get_buffer          func(unsafe.Pointer, int32) int32
	av_get_pix_fmt               func(string) int32
	av_strerror                  func(int32, *byte, uintptr) int32
	av_log_set_level             func(int32)
	av_opt_set                   func(unsafe.Pointer, string, string, int32) int32
	av_opt_set_int               func(unsafe.Pointer, string, int64, int32) int32
	avcodec_version              func() uint32
	avcodec_find_decoder_by_name func(string) unsafe.Pointer
	avcodec_alloc_context3       func(unsafe.Pointer) unsafe.Pointer
	avcodec_free_context         func(*unsafe.Pointer)
	avcodec_open2                func(unsafe.Pointer, unsafe.Pointer, unsafe.Pointer) int32
	avcodec_send_packet          func(unsafe.Pointer, unsafe.Pointer) int32
	avcodec_receive_frame        func(unsafe.Pointer, unsafe.Pointer) int32
	avcodec_flush_buffers        func(unsafe.Pointer)
	av_packet_alloc              func() unsafe.Pointer
	av_packet_free               func(*unsafe.Pointer)
	av_new_packet                func(unsafe.Pointer, int32) int32
	av_packet_unref              func(unsafe.Pointer)
	swscale_version              func() uint32
	sws_alloc_context            func() unsafe.Pointer
	sws_free_context             func(*unsafe.Pointer)
	sws_scale_frame              func(unsafe.Pointer, unsafe.Pointer, unsafe.Pointer) int32
	pixRGBA                      int32
}

var (
	ffOnce sync.Once
	ff     *ffLib
	ffErr  error
)

// LoadFFmpeg tries once to load compatible FFmpeg shared libraries via purego.
func LoadFFmpeg() error {
	ffOnce.Do(func() { ff, ffErr = loadFFmpeg() })
	return ffErr
}

func ffLibNames() (avutil, avcodec, swscale string) {
	switch runtime.GOOS {
	case "darwin":
		return fmt.Sprintf("libavutil.%d.dylib", ffAVUtilMajor),
			fmt.Sprintf("libavcodec.%d.dylib", ffAVCodecMajor),
			fmt.Sprintf("libswscale.%d.dylib", ffSWScaleMajor)
	case "windows":
		return fmt.Sprintf("avutil-%d.dll", ffAVUtilMajor),
			fmt.Sprintf("avcodec-%d.dll", ffAVCodecMajor),
			fmt.Sprintf("swscale-%d.dll", ffSWScaleMajor)
	default:
		return fmt.Sprintf("libavutil.so.%d", ffAVUtilMajor),
			fmt.Sprintf("libavcodec.so.%d", ffAVCodecMajor),
			fmt.Sprintf("libswscale.so.%d", ffSWScaleMajor)
	}
}

func ffSearchDirs() []string {
	var dirs []string
	if d := os.Getenv("LOOPCTRL_FFMPEG_DIR"); d != "" {
		dirs = append(dirs, d)
	}
	if exe, err := os.Executable(); err == nil {
		if real, err := filepath.EvalSymlinks(exe); err == nil {
			exe = real
		}
		dir := filepath.Dir(exe)
		if runtime.GOOS == "darwin" {
			dirs = append(dirs, filepath.Join(filepath.Dir(dir), "Frameworks"))
		}
		dirs = append(dirs, dir)
	}
	switch runtime.GOOS {
	case "darwin":
		dirs = append(dirs, "/opt/homebrew/opt/ffmpeg/lib", "/opt/homebrew/lib", "/usr/local/opt/ffmpeg/lib", "/usr/local/lib")
	case "linux", "freebsd", "netbsd":
		dirs = append(dirs, "", "/usr/lib/x86_64-linux-gnu", "/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib", "/usr/local/lib")
	case "windows":
		dirs = append(dirs, "")
	}
	return dirs
}

func loadFFmpeg() (*ffLib, error) {
	if unsafe.Sizeof(uintptr(0)) != 8 {
		return nil, fmt.Errorf("%w: 64-bit platform required", ErrFFmpegUnavailable)
	}
	avutilName, avcodecName, swscaleName := ffLibNames()
	open := func(name string) (uintptr, string, error) {
		for _, dir := range ffSearchDirs() {
			p := name
			if dir != "" {
				p = filepath.Join(dir, name)
				if _, err := os.Stat(p); err != nil {
					continue
				}
			}
			if h, err := openLibrary(p); err == nil {
				if dir == "" {
					dir = "system"
				}
				return h, dir, nil
			}
		}
		return 0, "", ErrFFmpegUnavailable
	}

	l := &ffLib{}
	hUtil, d1, err := open(avutilName)
	if err != nil {
		return nil, err
	}
	hCodec, d2, err := open(avcodecName)
	if err != nil {
		return nil, err
	}
	hSws, d3, err := open(swscaleName)
	if err != nil {
		return nil, err
	}
	l.dirs = []string{d1, d2, d3}

	var missing []string
	reg := func(fptr any, h uintptr, name string) {
		sym, err := lookupSymbol(h, name)
		if err != nil || sym == 0 {
			missing = append(missing, name)
			return
		}
		purego.RegisterFunc(fptr, sym)
	}
	reg(&l.avutil_version, hUtil, "avutil_version")
	reg(&l.av_frame_alloc, hUtil, "av_frame_alloc")
	reg(&l.av_frame_free, hUtil, "av_frame_free")
	reg(&l.av_frame_unref, hUtil, "av_frame_unref")
	reg(&l.av_frame_get_buffer, hUtil, "av_frame_get_buffer")
	reg(&l.av_get_pix_fmt, hUtil, "av_get_pix_fmt")
	reg(&l.av_strerror, hUtil, "av_strerror")
	reg(&l.av_log_set_level, hUtil, "av_log_set_level")
	reg(&l.av_opt_set, hUtil, "av_opt_set")
	reg(&l.av_opt_set_int, hUtil, "av_opt_set_int")

	reg(&l.avcodec_version, hCodec, "avcodec_version")
	reg(&l.avcodec_find_decoder_by_name, hCodec, "avcodec_find_decoder_by_name")
	reg(&l.avcodec_alloc_context3, hCodec, "avcodec_alloc_context3")
	reg(&l.avcodec_free_context, hCodec, "avcodec_free_context")
	reg(&l.avcodec_open2, hCodec, "avcodec_open2")
	reg(&l.avcodec_send_packet, hCodec, "avcodec_send_packet")
	reg(&l.avcodec_receive_frame, hCodec, "avcodec_receive_frame")
	reg(&l.avcodec_flush_buffers, hCodec, "avcodec_flush_buffers")
	reg(&l.av_packet_alloc, hCodec, "av_packet_alloc")
	reg(&l.av_packet_free, hCodec, "av_packet_free")
	reg(&l.av_new_packet, hCodec, "av_new_packet")
	reg(&l.av_packet_unref, hCodec, "av_packet_unref")

	reg(&l.swscale_version, hSws, "swscale_version")
	reg(&l.sws_alloc_context, hSws, "sws_alloc_context")
	reg(&l.sws_free_context, hSws, "sws_free_context")
	reg(&l.sws_scale_frame, hSws, "sws_scale_frame")
	if len(missing) > 0 {
		return nil, fmt.Errorf("%w: missing symbols %s", ErrFFmpegUnavailable, strings.Join(missing, ", "))
	}

	if l.avcodec_version()>>16 != ffAVCodecMajor || l.avutil_version()>>16 != ffAVUtilMajor || l.swscale_version()>>16 != ffSWScaleMajor {
		return nil, ErrFFmpegUnavailable
	}
	l.av_log_set_level(ffLogQuiet)
	l.pixRGBA = l.av_get_pix_fmt("rgba")
	if l.pixRGBA < 0 {
		return nil, ErrFFmpegUnavailable
	}
	if !checkFFLayout(l) {
		return nil, ErrFFmpegUnavailable
	}
	return l, nil
}

func checkFFLayout(l *ffLib) bool {
	f := l.av_frame_alloc()
	if f == nil {
		return false
	}
	defer l.av_frame_free(&f)
	ffPutInt32(f, ffFrameWidth, 16)
	ffPutInt32(f, ffFrameHeight, 8)
	ffPutInt32(f, ffFrameFormat, l.pixRGBA)
	if l.av_frame_get_buffer(f, 0) < 0 {
		return false
	}
	if ffPtrAt(f, ffFrameData) == nil || ffGetInt32(f, ffFrameLinesize) < 64 || ffPtrAt(f, ffFrameBuf) == nil {
		return false
	}
	p := l.av_packet_alloc()
	if p == nil {
		return false
	}
	defer l.av_packet_free(&p)
	if l.av_new_packet(p, 64) < 0 {
		return false
	}
	okPkt := ffGetInt32(p, ffPacketSize) == 64 && ffPtrAt(p, ffPacketData) != nil && ffPtrAt(p, ffPacketBuf) != nil
	l.av_packet_unref(p)
	if !okPkt {
		return false
	}
	c := l.avcodec_find_decoder_by_name("h264")
	if c == nil {
		return false
	}
	ctx := l.avcodec_alloc_context3(c)
	if ctx == nil {
		return false
	}
	defer l.avcodec_free_context(&ctx)
	if ffGetInt32(ctx, ffCtxCodecID) != ffGetInt32(c, ffCodecID) {
		return false
	}
	if l.av_opt_set_int(ctx, "threads", 2, 0) < 0 {
		return false
	}
	return ffGetInt32(ctx, ffCtxThreadCount) == 2 && ffPtrAt(ctx, ffCtxHWDeviceCtx) == nil && ffPtrAt(ctx, ffCtxHWFramesCtx) == nil
}

// Decoder wraps FFmpeg libavcodec + libswscale when loaded.
type Decoder struct {
	l     *ffLib
	ctx   unsafe.Pointer
	pkt   unsafe.Pointer
	frame unsafe.Pointer
	dst   unsafe.Pointer
	sws   unsafe.Pointer
}

// NewDecoder opens an FFmpeg software decoder for codec when FFmpeg is available.
func NewDecoder(codec Codec) (*Decoder, error) {
	if err := LoadFFmpeg(); err != nil {
		return nil, err
	}
	l := ff
	c := l.avcodec_find_decoder_by_name(string(codec))
	if c == nil {
		return nil, fmt.Errorf("%w: no %s decoder", ErrFFmpegUnavailable, codec)
	}
	d := &Decoder{l: l}
	d.ctx = l.avcodec_alloc_context3(c)
	if d.ctx == nil {
		return nil, ErrFFmpegUnavailable
	}
	threads := min(runtime.NumCPU(), 4)
	l.av_opt_set_int(d.ctx, "threads", int64(threads), 0)
	l.av_opt_set(d.ctx, "thread_type", "slice", 0)
	l.av_opt_set(d.ctx, "flags", "+low_delay", 0)
	if r := l.avcodec_open2(d.ctx, c, nil); r < 0 {
		d.Close()
		return nil, ErrFFmpegUnavailable
	}
	d.pkt = l.av_packet_alloc()
	d.frame = l.av_frame_alloc()
	d.dst = l.av_frame_alloc()
	d.sws = l.sws_alloc_context()
	if d.pkt == nil || d.frame == nil || d.dst == nil || d.sws == nil {
		d.Close()
		return nil, ErrFFmpegUnavailable
	}
	l.av_opt_set_int(d.sws, "sws_flags", ffSwsFastBilinear, 0)
	return d, nil
}

// Decode converts an Annex B access unit into an RGBA image if a picture becomes ready.
func (d *Decoder) Decode(annexB []byte, keyframe bool) (*image.RGBA, bool, error) {
	if len(annexB) == 0 {
		return nil, false, nil
	}
	l := d.l
	if r := l.av_new_packet(d.pkt, int32(len(annexB))); r < 0 {
		return nil, false, fmt.Errorf("av_new_packet: %d", r)
	}
	buf := unsafe.Slice((*byte)(ffPtrAt(d.pkt, ffPacketData)), len(annexB))
	copy(buf, annexB)
	if keyframe {
		ffPutInt32(d.pkt, ffPacketFlags, ffPktFlagKey)
	}
	r := l.avcodec_send_packet(d.ctx, d.pkt)
	l.av_packet_unref(d.pkt)
	if r < 0 && r != ffErrorEAGAIN {
		return nil, false, fmt.Errorf("avcodec_send_packet: %d", r)
	}

	l.av_frame_unref(d.frame)
	r = l.avcodec_receive_frame(d.ctx, d.frame)
	if r == ffErrorEAGAIN || r == ffErrorEOF {
		return nil, false, nil
	}
	if r < 0 {
		return nil, false, fmt.Errorf("avcodec_receive_frame: %d", r)
	}

	w := int(ffGetInt32(d.frame, ffFrameWidth))
	h := int(ffGetInt32(d.frame, ffFrameHeight))
	if w <= 0 || h <= 0 || w > ffMaxDim || h > ffMaxDim {
		l.av_frame_unref(d.frame)
		return nil, false, fmt.Errorf("invalid frame dimensions %dx%d", w, h)
	}

	rgba := image.NewRGBA(image.Rect(0, 0, w, h))
	ffPutPtr(d.dst, ffFrameData, unsafe.Pointer(&rgba.Pix[0]))
	ffPutInt32(d.dst, ffFrameLinesize, int32(rgba.Stride))
	ffPutInt32(d.dst, ffFrameWidth, int32(w))
	ffPutInt32(d.dst, ffFrameHeight, int32(h))
	ffPutInt32(d.dst, ffFrameFormat, l.pixRGBA)
	sr := l.sws_scale_frame(d.sws, d.dst, d.frame)
	ffPutPtr(d.dst, ffFrameData, nil)
	ffPutInt32(d.dst, ffFrameLinesize, 0)
	runtime.KeepAlive(rgba)
	if sr < 0 {
		return nil, false, fmt.Errorf("sws_scale_frame: %d", sr)
	}
	return rgba, true, nil
}

// Close releases FFmpeg decoder allocations.
func (d *Decoder) Close() {
	if d == nil {
		return
	}
	l := d.l
	if l == nil {
		return
	}
	if d.frame != nil {
		l.av_frame_free(&d.frame)
	}
	if d.dst != nil {
		l.av_frame_free(&d.dst)
	}
	if d.pkt != nil {
		l.av_packet_free(&d.pkt)
	}
	if d.sws != nil {
		l.sws_free_context(&d.sws)
	}
	if d.ctx != nil {
		l.avcodec_free_context(&d.ctx)
	}
}

func ffPtrAt(base unsafe.Pointer, off uintptr) unsafe.Pointer {
	return *(*unsafe.Pointer)(unsafe.Add(base, off))
}
func ffPutPtr(base unsafe.Pointer, off uintptr, v unsafe.Pointer) {
	*(*unsafe.Pointer)(unsafe.Add(base, off)) = v
}
func ffGetInt32(base unsafe.Pointer, off uintptr) int32 {
	return *(*int32)(unsafe.Add(base, off))
}
func ffPutInt32(base unsafe.Pointer, off uintptr, v int32) {
	*(*int32)(unsafe.Add(base, off)) = v
}
