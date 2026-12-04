// Package loopctrl implements the LoopCtrl v1 encrypted protocol, X25519 pairing,
// AES-256-GCM screen stream client, Relay admin integration, multi-transport
// discovery, and USB loopctrl-pair wrapper.
package loopctrl

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
)

// Domain separation labels from LoopCtrlKit/SecureEnvelope.swift and ScreenStreamWire.swift.
const (
	LabelMac      = "loopctrl-v1|mac"
	LabelEncReq   = "loopctrl-v1|enc-req"
	LabelEncResp  = "loopctrl-v1|enc-resp"
	LabelPair     = "loopctrl-pair"
	LabelWrap     = "loopctrl-wrap"
	LabelStreamV1 = "loopctrl-stream-v1"
)

// Envelope is the sealed v1 request wire format sent to POST /rpc.
type Envelope struct {
	V     int    `json:"v"`
	Tok   string `json:"tok"`
	TS    int64  `json:"ts"`
	Nonce string `json:"nonce"`
	CT    string `json:"ct"`
	Tag   string `json:"tag"`
}

// ResponseEnvelope is the sealed v1 response wire format returned by POST /rpc.
type ResponseEnvelope struct {
	V     int    `json:"v"`
	Nonce string `json:"nonce"`
	CT    string `json:"ct"`
	Tag   string `json:"tag"`
}

// HMACSHA256 computes HMAC-SHA256(key, data).
func HMACSHA256(key, data []byte) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write(data)
	return mac.Sum(nil)
}

// TokenIDBytes returns the 4-byte lookup prefix of SHA256(key).
func TokenIDBytes(key []byte) []byte {
	h := sha256.Sum256(key)
	out := make([]byte, 4)
	copy(out, h[:4])
	return out
}

// TokenID returns the 8-hex-char lookup id derived from a 32-byte pairing key.
func TokenID(key []byte) string {
	return hex.EncodeToString(TokenIDBytes(key))
}

// KeyID returns the full 64-hex-char SHA256 digest of a raw X25519 public key.
func KeyID(pub []byte) string {
	h := sha256.Sum256(pub)
	return hex.EncodeToString(h[:])
}

// Fingerprint returns the short 8-hex-char fingerprint displayed in pairing prompts.
func Fingerprint(pub []byte) string {
	return KeyID(pub)[:8]
}

// RandomBytes returns n cryptographically random bytes.
func RandomBytes(n int) ([]byte, error) {
	buf := make([]byte, n)
	if _, err := io.ReadFull(rand.Reader, buf); err != nil {
		return nil, err
	}
	return buf, nil
}

// KeystreamXOR implements LoopCtrl's PRF-CTR stream cipher:
// keystream_i = HMAC-SHA256(key, nonce || be32(i)).
func KeystreamXOR(key, nonce, data []byte) []byte {
	if len(data) == 0 {
		return nil
	}
	out := make([]byte, len(data))
	block := make([]byte, len(nonce)+4)
	copy(block, nonce)

	var counter uint32
	offset := 0
	for offset < len(data) {
		binary.BigEndian.PutUint32(block[len(nonce):], counter)
		ks := HMACSHA256(key, block)
		n := min(len(ks), len(data)-offset)
		for i := range n {
			out[offset+i] = data[offset+i] ^ ks[i]
		}
		offset += n
		counter++
	}
	return out
}

// SealRequestEnvelope encrypts and authenticates a JSON-RPC request body.
func SealRequestEnvelope(key, nonce []byte, ts int64, body []byte) (Envelope, error) {
	if len(key) != 32 {
		return Envelope{}, fmt.Errorf("pairing key must be 32 bytes, got %d", len(key))
	}
	if len(nonce) != 16 {
		return Envelope{}, fmt.Errorf("nonce must be 16 bytes, got %d", len(nonce))
	}
	tok4 := TokenIDBytes(key)
	kMac := HMACSHA256(key, append([]byte(LabelMac), nonce...))
	kEncReq := HMACSHA256(key, append([]byte(LabelEncReq), nonce...))
	ct := KeystreamXOR(kEncReq, nonce, body)

	signed := make([]byte, 0, 2+4+8+len(nonce)+len(ct))
	signed = append(signed, "v1"...)
	signed = append(signed, tok4...)
	var tsBuf [8]byte
	binary.BigEndian.PutUint64(tsBuf[:], uint64(ts))
	signed = append(signed, tsBuf[:]...)
	signed = append(signed, nonce...)
	signed = append(signed, ct...)
	tag := HMACSHA256(kMac, signed)

	return Envelope{
		V:     1,
		Tok:   hex.EncodeToString(tok4),
		TS:    ts,
		Nonce: hex.EncodeToString(nonce),
		CT:    base64.StdEncoding.EncodeToString(ct),
		Tag:   hex.EncodeToString(tag),
	}, nil
}

// OpenRequestEnvelope verifies and decrypts a sealed v1 request envelope.
func OpenRequestEnvelope(env Envelope, key []byte) ([]byte, []byte, error) {
	if env.V != 1 {
		return nil, nil, errors.New("unsupported envelope version")
	}
	tok4, err := hex.DecodeString(env.Tok)
	if err != nil || len(tok4) != 4 {
		return nil, nil, errors.New("invalid tok")
	}
	nonce, err := hex.DecodeString(env.Nonce)
	if err != nil || len(nonce) != 16 {
		return nil, nil, errors.New("invalid nonce")
	}
	ct, err := base64.StdEncoding.DecodeString(env.CT)
	if err != nil {
		return nil, nil, errors.New("invalid ct")
	}
	tag, err := hex.DecodeString(env.Tag)
	if err != nil || len(tag) != 32 {
		return nil, nil, errors.New("invalid tag")
	}

	kMac := HMACSHA256(key, append([]byte(LabelMac), nonce...))
	signed := make([]byte, 0, 2+4+8+len(nonce)+len(ct))
	signed = append(signed, "v1"...)
	signed = append(signed, tok4...)
	var tsBuf [8]byte
	binary.BigEndian.PutUint64(tsBuf[:], uint64(env.TS))
	signed = append(signed, tsBuf[:]...)
	signed = append(signed, nonce...)
	signed = append(signed, ct...)
	expectedTag := HMACSHA256(kMac, signed)
	if subtle.ConstantTimeCompare(tag, expectedTag) != 1 {
		return nil, nil, errors.New("request MAC mismatch")
	}

	kEncReq := HMACSHA256(key, append([]byte(LabelEncReq), nonce...))
	plain := KeystreamXOR(kEncReq, nonce, ct)
	return plain, nonce, nil
}

// SealResponseEnvelope seals a JSON-RPC response under the request's nonce.
func SealResponseEnvelope(key, nonce, body []byte) (ResponseEnvelope, error) {
	if len(nonce) != 16 {
		return ResponseEnvelope{}, errors.New("nonce must be 16 bytes")
	}
	kMac := HMACSHA256(key, append([]byte(LabelMac), nonce...))
	kEncResp := HMACSHA256(key, append([]byte(LabelEncResp), nonce...))
	respCT := KeystreamXOR(kEncResp, nonce, body)

	signed := make([]byte, 0, 4+len(nonce)+len(respCT))
	signed = append(signed, "resp"...)
	signed = append(signed, nonce...)
	signed = append(signed, respCT...)
	tag := HMACSHA256(kMac, signed)

	return ResponseEnvelope{
		V:     1,
		Nonce: hex.EncodeToString(nonce),
		CT:    base64.StdEncoding.EncodeToString(respCT),
		Tag:   hex.EncodeToString(tag),
	}, nil
}

// OpenResponseEnvelope verifies the response MAC and decrypts the response payload.
func OpenResponseEnvelope(resp ResponseEnvelope, key, reqNonce []byte) ([]byte, error) {
	if resp.V != 1 {
		return nil, errors.New("unsupported response version")
	}
	respNonce, err := hex.DecodeString(resp.Nonce)
	if err != nil || subtle.ConstantTimeCompare(respNonce, reqNonce) != 1 {
		return nil, errors.New("response nonce mismatch")
	}
	ct, err := base64.StdEncoding.DecodeString(resp.CT)
	if err != nil {
		return nil, errors.New("invalid response ct")
	}
	tag, err := hex.DecodeString(resp.Tag)
	if err != nil || len(tag) != 32 {
		return nil, errors.New("invalid response tag")
	}

	kMac := HMACSHA256(key, append([]byte(LabelMac), reqNonce...))
	signed := make([]byte, 0, 4+len(reqNonce)+len(ct))
	signed = append(signed, "resp"...)
	signed = append(signed, reqNonce...)
	signed = append(signed, ct...)
	expectedTag := HMACSHA256(kMac, signed)
	if subtle.ConstantTimeCompare(tag, expectedTag) != 1 {
		return nil, errors.New("response MAC mismatch")
	}

	kEncResp := HMACSHA256(key, append([]byte(LabelEncResp), reqNonce...))
	return KeystreamXOR(kEncResp, reqNonce, ct), nil
}

// GenerateX25519Key creates a new Curve25519 key pair for pairing or operator identity.
func GenerateX25519Key() (*ecdh.PrivateKey, error) {
	return ecdh.X25519().GenerateKey(rand.Reader)
}

// WrapPairKey wraps a 32-byte pairing key from devicePriv to clientPubBytes (device side).
func WrapPairKey(devicePriv *ecdh.PrivateKey, clientPubBytes, pairingKey []byte) (string, error) {
	peer, err := ecdh.X25519().NewPublicKey(clientPubBytes)
	if err != nil {
		return "", err
	}
	shared, err := devicePriv.ECDH(peer)
	if err != nil {
		return "", err
	}
	msg := make([]byte, 0, len(LabelPair)+len(clientPubBytes)+len(devicePriv.PublicKey().Bytes()))
	msg = append(msg, LabelPair...)
	msg = append(msg, clientPubBytes...)
	msg = append(msg, devicePriv.PublicKey().Bytes()...)
	kWrap := HMACSHA256(shared, msg)
	pad := HMACSHA256(kWrap, []byte(LabelWrap))
	if len(pad) < len(pairingKey) {
		return "", errors.New("wrap pad too short")
	}
	ct := make([]byte, len(pairingKey))
	for i := range pairingKey {
		ct[i] = pairingKey[i] ^ pad[i]
	}
	return hex.EncodeToString(ct), nil
}

// UnwrapPairKey unwraps the 32-byte pairing key returned by POST /pair.
func UnwrapPairKey(clientPriv *ecdh.PrivateKey, devicePubBytes []byte, tokenCTHex string) ([]byte, error) {
	peer, err := ecdh.X25519().NewPublicKey(devicePubBytes)
	if err != nil {
		return nil, fmt.Errorf("invalid device public key: %w", err)
	}
	shared, err := clientPriv.ECDH(peer)
	if err != nil {
		return nil, fmt.Errorf("x25519 agreement failed: %w", err)
	}
	clientPub := clientPriv.PublicKey().Bytes()
	msg := make([]byte, 0, len(LabelPair)+len(clientPub)+len(devicePubBytes))
	msg = append(msg, LabelPair...)
	msg = append(msg, clientPub...)
	msg = append(msg, devicePubBytes...)
	kWrap := HMACSHA256(shared, msg)
	pad := HMACSHA256(kWrap, []byte(LabelWrap))

	ct, err := hex.DecodeString(tokenCTHex)
	if err != nil || len(ct) != 32 {
		return nil, errors.New("invalid token_ct hex")
	}
	key := make([]byte, len(ct))
	for i := range ct {
		key[i] = ct[i] ^ pad[i]
	}
	return key, nil
}

// DeriveStreamKey derives the AES-256-GCM key for GET /stream?enc=1.
func DeriveStreamKey(pairingKey, salt []byte) []byte {
	msg := make([]byte, 0, len(LabelStreamV1)+len(salt))
	msg = append(msg, LabelStreamV1...)
	msg = append(msg, salt...)
	return HMACSHA256(pairingKey, msg)
}

// SealStreamPayload encrypts a stream message payload using AES-256-GCM.
func SealStreamPayload(streamKey []byte, counter uint64, msgType byte, plaintext []byte) ([]byte, error) {
	block, err := aes.NewCipher(streamKey)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	var iv [12]byte
	binary.BigEndian.PutUint64(iv[4:], counter)
	return gcm.Seal(nil, iv[:], plaintext, []byte{msgType}), nil
}

// OpenStreamPayload decrypts an AES-256-GCM stream message payload.
func OpenStreamPayload(streamKey []byte, counter uint64, msgType byte, ciphertext []byte) ([]byte, error) {
	block, err := aes.NewCipher(streamKey)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	var iv [12]byte
	binary.BigEndian.PutUint64(iv[4:], counter)
	return gcm.Open(nil, iv[:], ciphertext, []byte{msgType})
}
