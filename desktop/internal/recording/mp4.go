// Package recording provides a pure-Go, zero-dependency fragmented MP4
// (ISO-BMFF) recorder with a built-in privacy gate so locked screens, blocked
// apps, and human takeover segments are never written to disk.
package recording

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"strings"
)

const videoTimescale = 90000

// Writer emits a standard fragmented MP4 (ftyp+moov followed by moof+mdat fragments)
// directly from AVCC/HVCC length-prefixed access units without re-encoding.
type Writer struct {
	w      io.Writer
	seq    uint32
	dts    uint64
	inited bool
}

// NewWriter creates a fragmented MP4 writer targeting w.
func NewWriter(w io.Writer) *Writer {
	return &Writer{w: w, seq: 1}
}

// WriteInit writes the ftyp and moov boxes using raw avcC or hvcC decoder configuration.
func (w *Writer) WriteInit(codec string, width, height int, codecConfig []byte) error {
	if w.inited {
		return nil
	}
	if width <= 0 || height <= 0 {
		return errors.New("mp4 init requires positive dimensions")
	}
	if len(codecConfig) == 0 {
		return errors.New("mp4 init requires codec configuration bytes")
	}

	sampleTag := "avc1"
	cfgTag := "avcC"
	if strings.Contains(strings.ToLower(codec), "hevc") || strings.Contains(strings.ToLower(codec), "265") {
		sampleTag = "hvc1"
		cfgTag = "hvcC"
	}

	var buf bytes.Buffer
	// ftyp box
	writeBox(&buf, "ftyp", func(b *bytes.Buffer) {
		b.WriteString("isom")
		binary.Write(b, binary.BigEndian, uint32(0x00000200))
		b.WriteString("isom")
		b.WriteString("iso5")
		b.WriteString("iso6")
		b.WriteString("mp41")
	})

	// moov box
	writeBox(&buf, "moov", func(b *bytes.Buffer) {
		// mvhd (version 0)
		writeFullBox(b, "mvhd", 0, 0, func(b *bytes.Buffer) {
			b.Write(make([]byte, 8))                                     // creation/mod time
			binary.Write(b, binary.BigEndian, uint32(videoTimescale))    // timescale
			binary.Write(b, binary.BigEndian, uint32(0))                 // duration
			binary.Write(b, binary.BigEndian, uint32(0x00010000))        // rate 1.0
			binary.Write(b, binary.BigEndian, uint16(0x0100))            // volume 1.0
			b.Write(make([]byte, 10))                                    // reserved
			writeIdentityMatrix(b)                                       // 36 bytes
			b.Write(make([]byte, 24))                                    // pre_defined
			binary.Write(b, binary.BigEndian, uint32(2))                 // next_track_ID
		})

		// trak
		writeBox(b, "trak", func(b *bytes.Buffer) {
			writeFullBox(b, "tkhd", 0, 0x000007, func(b *bytes.Buffer) {
				b.Write(make([]byte, 8)) // creation/mod time
				binary.Write(b, binary.BigEndian, uint32(1))
				b.Write(make([]byte, 4)) // reserved
				binary.Write(b, binary.BigEndian, uint32(0))
				b.Write(make([]byte, 8))  // reserved
				binary.Write(b, binary.BigEndian, uint16(0)) // layer
				binary.Write(b, binary.BigEndian, uint16(0)) // alternate_group
				binary.Write(b, binary.BigEndian, uint16(0)) // volume
				b.Write(make([]byte, 2))
				writeIdentityMatrix(b)
				binary.Write(b, binary.BigEndian, uint32(width)<<16)
				binary.Write(b, binary.BigEndian, uint32(height)<<16)
			})

			writeBox(b, "mdia", func(b *bytes.Buffer) {
				writeFullBox(b, "mdhd", 0, 0, func(b *bytes.Buffer) {
					b.Write(make([]byte, 8))
					binary.Write(b, binary.BigEndian, uint32(videoTimescale))
					binary.Write(b, binary.BigEndian, uint32(0))
					binary.Write(b, binary.BigEndian, uint16(0x55c4)) // "und"
					binary.Write(b, binary.BigEndian, uint16(0))
				})
				writeFullBox(b, "hdlr", 0, 0, func(b *bytes.Buffer) {
					binary.Write(b, binary.BigEndian, uint32(0))
					b.WriteString("vide")
					b.Write(make([]byte, 12))
					b.WriteString("VideoHandler")
					b.WriteByte(0)
				})
				writeBox(b, "minf", func(b *bytes.Buffer) {
					writeFullBox(b, "vmhd", 0, 1, func(b *bytes.Buffer) {
						b.Write(make([]byte, 8))
					})
					writeBox(b, "dinf", func(b *bytes.Buffer) {
						writeFullBox(b, "dref", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(1))
							writeFullBox(b, "url ", 0, 1, func(*bytes.Buffer) {})
						})
					})
					writeBox(b, "stbl", func(b *bytes.Buffer) {
						writeFullBox(b, "stsd", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(1))
							writeBox(b, sampleTag, func(b *bytes.Buffer) {
								b.Write(make([]byte, 6))                     // reserved
								binary.Write(b, binary.BigEndian, uint16(1)) // data_reference_index
								b.Write(make([]byte, 16))                    // pre_defined + reserved
								binary.Write(b, binary.BigEndian, uint16(width))
								binary.Write(b, binary.BigEndian, uint16(height))
								binary.Write(b, binary.BigEndian, uint32(0x00480000)) // 72 dpi
								binary.Write(b, binary.BigEndian, uint32(0x00480000)) // 72 dpi
								binary.Write(b, binary.BigEndian, uint32(0))
								binary.Write(b, binary.BigEndian, uint16(1)) // frame_count
								b.Write(make([]byte, 32))                    // compressorname
								binary.Write(b, binary.BigEndian, uint16(0x0018))
								binary.Write(b, binary.BigEndian, int16(-1))
								writeBox(b, cfgTag, func(b *bytes.Buffer) {
									b.Write(codecConfig)
								})
							})
						})
						writeFullBox(b, "stts", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(0))
						})
						writeFullBox(b, "stsc", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(0))
						})
						writeFullBox(b, "stsz", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(0))
							binary.Write(b, binary.BigEndian, uint32(0))
						})
						writeFullBox(b, "stco", 0, 0, func(b *bytes.Buffer) {
							binary.Write(b, binary.BigEndian, uint32(0))
						})
					})
				})
			})
		})

		// mvex -> trex
		writeBox(b, "mvex", func(b *bytes.Buffer) {
			writeFullBox(b, "trex", 0, 0, func(b *bytes.Buffer) {
				binary.Write(b, binary.BigEndian, uint32(1))    // track_ID
				binary.Write(b, binary.BigEndian, uint32(1))    // default_sample_description_index
				binary.Write(b, binary.BigEndian, uint32(3000)) // default_sample_duration (33.3ms)
				binary.Write(b, binary.BigEndian, uint32(0))    // default_sample_size
				binary.Write(b, binary.BigEndian, uint32(0))    // default_sample_flags
			})
		})
	})

	if _, err := w.w.Write(buf.Bytes()); err != nil {
		return err
	}
	w.inited = true
	return nil
}

// WriteSample emits one moof+mdat fragment containing a single access unit.
func (w *Writer) WriteSample(data []byte, durationTicks uint32, keyframe bool) error {
	if !w.inited {
		return errors.New("WriteInit must be called before WriteSample")
	}
	if len(data) == 0 {
		return nil
	}
	if durationTicks == 0 {
		durationTicks = 3000 // ~30fps fallback at 90kHz
	}

	var sampleFlags uint32 = 0x01010000 // non-sync sample
	if keyframe {
		sampleFlags = 0x02000000 // sync / IDR sample
	}

	var moof bytes.Buffer
	var dataOffsetPos int

	writeBox(&moof, "moof", func(b *bytes.Buffer) {
		writeFullBox(b, "mfhd", 0, 0, func(b *bytes.Buffer) {
			binary.Write(b, binary.BigEndian, w.seq)
		})
		writeBox(b, "traf", func(b *bytes.Buffer) {
			// default-base-is-moof (0x020000)
			writeFullBox(b, "tfhd", 0, 0x020000, func(b *bytes.Buffer) {
				binary.Write(b, binary.BigEndian, uint32(1))
			})
			writeFullBox(b, "tfdt", 1, 0, func(b *bytes.Buffer) {
				binary.Write(b, binary.BigEndian, w.dts)
			})
			// flags: data-offset-present (0x01) + duration (0x100) + size (0x200) + flags (0x400)
			writeFullBox(b, "trun", 0, 0x000701, func(b *bytes.Buffer) {
				binary.Write(b, binary.BigEndian, uint32(1)) // sample_count
				dataOffsetPos = b.Len()
				binary.Write(b, binary.BigEndian, int32(0)) // placeholder, patched below
				binary.Write(b, binary.BigEndian, durationTicks)
				binary.Write(b, binary.BigEndian, uint32(len(data)))
				binary.Write(b, binary.BigEndian, sampleFlags)
			})
		})
	})

	moofBytes := moof.Bytes()
	dataOffset := int32(len(moofBytes) + 8)
	binary.BigEndian.PutUint32(moofBytes[dataOffsetPos:dataOffsetPos+4], uint32(dataOffset))

	var mdatHead [8]byte
	binary.BigEndian.PutUint32(mdatHead[0:4], uint32(8+len(data)))
	copy(mdatHead[4:8], "mdat")

	if _, err := w.w.Write(moofBytes); err != nil {
		return err
	}
	if _, err := w.w.Write(mdatHead[:]); err != nil {
		return err
	}
	if _, err := w.w.Write(data); err != nil {
		return err
	}

	w.seq++
	w.dts += uint64(durationTicks)
	return nil
}

func writeBox(dst *bytes.Buffer, typ string, body func(*bytes.Buffer)) {
	start := dst.Len()
	dst.Write(make([]byte, 4))
	dst.WriteString(typ[:4])
	body(dst)
	size := uint32(dst.Len() - start)
	binary.BigEndian.PutUint32(dst.Bytes()[start:start+4], size)
}

func writeFullBox(dst *bytes.Buffer, typ string, version byte, flags uint32, body func(*bytes.Buffer)) {
	writeBox(dst, typ, func(b *bytes.Buffer) {
		b.WriteByte(version)
		b.WriteByte(byte(flags >> 16))
		b.WriteByte(byte(flags >> 8))
		b.WriteByte(byte(flags))
		body(b)
	})
}

func writeIdentityMatrix(dst *bytes.Buffer) {
	var mat = [9]uint32{
		0x00010000, 0, 0,
		0, 0x00010000, 0,
		0, 0, 0x40000000,
	}
	for _, v := range mat {
		_ = binary.Write(dst, binary.BigEndian, v)
	}
}
