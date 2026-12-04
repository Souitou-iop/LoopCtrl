package video

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
)

// Codec identifies a normalized video codec.
type Codec string

const (
	CodecH264 Codec = "h264"
	CodecHEVC Codec = "hevc"
)

var annexBStart = []byte{0x00, 0x00, 0x00, 0x01}

// NormalizeCodec maps codec strings (such as "avc1.42e01e" or "hvc1") to CodecH264/CodecHEVC.
func NormalizeCodec(s string) Codec {
	l := strings.ToLower(strings.TrimSpace(s))
	if strings.Contains(l, "hvc") || strings.Contains(l, "hev") || strings.Contains(l, "265") {
		return CodecHEVC
	}
	return CodecH264
}

// ParseAVCC extracts SPS/PPS parameter sets and NALU length byte width from an ISO-BMFF avcC box payload.
func ParseAVCC(avcC []byte) (params [][]byte, nalLenSize int, err error) {
	if len(avcC) < 7 {
		return nil, 0, fmt.Errorf("video: avcC too short (%d bytes)", len(avcC))
	}
	nalLenSize = int(avcC[4]&0x03) + 1
	pos := 5

	numSPS := int(avcC[pos] & 0x1f)
	pos++
	for i := 0; i < numSPS; i++ {
		if pos+2 > len(avcC) {
			return nil, 0, errors.New("video: truncated avcC SPS length")
		}
		n := int(binary.BigEndian.Uint16(avcC[pos : pos+2]))
		pos += 2
		if n <= 0 || pos+n > len(avcC) {
			return nil, 0, errors.New("video: invalid avcC SPS entry")
		}
		params = append(params, append([]byte(nil), avcC[pos:pos+n]...))
		pos += n
	}

	if pos >= len(avcC) {
		return nil, 0, errors.New("video: missing avcC PPS count")
	}
	numPPS := int(avcC[pos])
	pos++
	for i := 0; i < numPPS; i++ {
		if pos+2 > len(avcC) {
			return nil, 0, errors.New("video: truncated avcC PPS length")
		}
		n := int(binary.BigEndian.Uint16(avcC[pos : pos+2]))
		pos += 2
		if n <= 0 || pos+n > len(avcC) {
			return nil, 0, errors.New("video: invalid avcC PPS entry")
		}
		params = append(params, append([]byte(nil), avcC[pos:pos+n]...))
		pos += n
	}
	return params, nalLenSize, nil
}

// ParseHVCC extracts VPS/SPS/PPS arrays and NALU length byte width from an ISO-BMFF hvcC box payload.
func ParseHVCC(hvcC []byte) (params [][]byte, nalLenSize int, err error) {
	if len(hvcC) < 23 {
		return nil, 0, fmt.Errorf("video: hvcC too short (%d bytes)", len(hvcC))
	}
	nalLenSize = int(hvcC[21]&0x03) + 1
	numArrays := int(hvcC[22])
	pos := 23
	for a := 0; a < numArrays; a++ {
		if pos+3 > len(hvcC) {
			return nil, 0, errors.New("video: truncated hvcC array header")
		}
		pos++ // array_completeness + nal_unit_type
		numNalus := int(binary.BigEndian.Uint16(hvcC[pos : pos+2]))
		pos += 2
		for i := 0; i < numNalus; i++ {
			if pos+2 > len(hvcC) {
				return nil, 0, errors.New("video: truncated hvcC nal length")
			}
			n := int(binary.BigEndian.Uint16(hvcC[pos : pos+2]))
			pos += 2
			if n <= 0 || pos+n > len(hvcC) {
				return nil, 0, errors.New("video: invalid hvcC nal unit")
			}
			params = append(params, append([]byte(nil), hvcC[pos:pos+n]...))
			pos += n
		}
	}
	return params, nalLenSize, nil
}

// ToAnnexB converts an AVCC/HVCC length-prefixed access unit into an Annex B byte stream.
// If frame already uses Annex B start codes, it passes through intact.
func ToAnnexB(params [][]byte, nalLenSize int, frame []byte, includeParams bool) ([]byte, error) {
	if len(frame) == 0 {
		return nil, nil
	}
	if nalLenSize <= 0 || nalLenSize > 4 {
		nalLenSize = 4
	}

	var out bytes.Buffer
	if includeParams {
		for _, p := range params {
			out.Write(annexBStart)
			out.Write(p)
		}
	}

	if hasAnnexBPrefix(frame) {
		out.Write(frame)
		return out.Bytes(), nil
	}

	pos := 0
	for pos < len(frame) {
		if pos+nalLenSize > len(frame) {
			return nil, errors.New("video: truncated NALU length prefix")
		}
		var n int
		for i := 0; i < nalLenSize; i++ {
			n = (n << 8) | int(frame[pos+i])
		}
		pos += nalLenSize
		if n <= 0 || pos+n > len(frame) {
			return nil, fmt.Errorf("video: NALU length %d exceeds frame bounds (%d remaining)", n, len(frame)-pos)
		}
		out.Write(annexBStart)
		out.Write(frame[pos : pos+n])
		pos += n
	}
	return out.Bytes(), nil
}

func hasAnnexBPrefix(b []byte) bool {
	if len(b) >= 4 && b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 1 {
		return true
	}
	return len(b) >= 3 && b[0] == 0 && b[1] == 0 && b[2] == 1
}
