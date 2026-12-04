package loopctrl

import (
	"bytes"
	"encoding/hex"
	"testing"
	"time"
)

func TestEnvelopeRoundtripAndTamperRejection(t *testing.T) {
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 1)
	}
	nonce := make([]byte, 16)
	for i := range nonce {
		nonce[i] = byte(0xa0 + i)
	}
	plain := []byte(`{"jsonrpc":"2.0","method":"device_info","id":1}`)

	env, err := SealRequestEnvelope(key, nonce, time.Now().Unix(), plain)
	if err != nil {
		t.Fatalf("SealRequestEnvelope failed: %v", err)
	}
	if env.Tok != TokenID(key) {
		t.Fatalf("tok=%s want %s", env.Tok, TokenID(key))
	}
	gotPlain, gotNonce, err := OpenRequestEnvelope(env, key)
	if err != nil {
		t.Fatalf("OpenRequestEnvelope failed: %v", err)
	}
	if !bytes.Equal(gotPlain, plain) || !bytes.Equal(gotNonce, nonce) {
		t.Fatalf("decrypted mismatch: got=%q", gotPlain)
	}

	// Tamper tag -> must fail.
	badEnv := env
	tagBytes, _ := hex.DecodeString(badEnv.Tag)
	tagBytes[0] ^= 0xff
	badEnv.Tag = hex.EncodeToString(tagBytes)
	if _, _, err := OpenRequestEnvelope(badEnv, key); err == nil {
		t.Fatal("expected MAC mismatch on tampered tag")
	}

	// Response envelope roundtrip.
	respBody := []byte(`{"jsonrpc":"2.0","result":{"ok":true},"id":1}`)
	respEnv, err := SealResponseEnvelope(key, nonce, respBody)
	if err != nil {
		t.Fatalf("SealResponseEnvelope failed: %v", err)
	}
	gotResp, err := OpenResponseEnvelope(respEnv, key, nonce)
	if err != nil {
		t.Fatalf("OpenResponseEnvelope failed: %v", err)
	}
	if !bytes.Equal(gotResp, respBody) {
		t.Fatalf("response mismatch: %q", gotResp)
	}
}

func TestX25519PairKeyWrapUnwrap(t *testing.T) {
	clientPriv, err := GenerateX25519Key()
	if err != nil {
		t.Fatal(err)
	}
	devicePriv, err := GenerateX25519Key()
	if err != nil {
		t.Fatal(err)
	}
	secret := make([]byte, 32)
	for i := range secret {
		secret[i] = byte(0x55 ^ i)
	}

	ctHex, err := WrapPairKey(devicePriv, clientPriv.PublicKey().Bytes(), secret)
	if err != nil {
		t.Fatalf("WrapPairKey failed: %v", err)
	}
	unwrapped, err := UnwrapPairKey(clientPriv, devicePriv.PublicKey().Bytes(), ctHex)
	if err != nil {
		t.Fatalf("UnwrapPairKey failed: %v", err)
	}
	if !bytes.Equal(unwrapped, secret) {
		t.Fatalf("unwrapped=%x want %x", unwrapped, secret)
	}
}

func TestStreamAESGCMRoundtrip(t *testing.T) {
	pairingKey := bytes.Repeat([]byte{0x42}, 32)
	salt := bytes.Repeat([]byte{0x09}, 16)
	streamKey := DeriveStreamKey(pairingKey, salt)

	msg := []byte(`{"codec":"avc1.64002a","width":720,"height":1560}`)
	sealed, err := SealStreamPayload(streamKey, 0, 1, msg)
	if err != nil {
		t.Fatal(err)
	}
	opened, err := OpenStreamPayload(streamKey, 0, 1, sealed)
	if err != nil {
		t.Fatalf("OpenStreamPayload failed: %v", err)
	}
	if !bytes.Equal(opened, msg) {
		t.Fatalf("opened=%q want %q", opened, msg)
	}
	// Wrong msgType (AAD) must fail.
	if _, err := OpenStreamPayload(streamKey, 0, 2, sealed); err == nil {
		t.Fatal("expected AAD mismatch failure")
	}
}
