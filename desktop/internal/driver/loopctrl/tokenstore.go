package loopctrl

import (
	"crypto/ecdh"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// TokenRecord matches ~/.loopctrl/token.json entries created by loopctrl_rpc.py.
type TokenRecord struct {
	Key        string   `json:"key"`
	Tok        string   `json:"tok"`
	DeviceID   string   `json:"device_id,omitempty"`
	DeviceName string   `json:"device_name,omitempty"`
	Addresses  []string `json:"addresses,omitempty"`
}

// TokenStore persists per-device 32-byte pairing keys with 0600 permissions.
type TokenStore struct {
	mu   sync.Mutex
	path string
}

// DefaultTokenStorePath returns ~/.loopctrl/token.json.
func DefaultTokenStorePath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "token.json"
	}
	return filepath.Join(home, ".loopctrl", "token.json")
}

// NewTokenStore opens or creates a file-backed TokenStore at path.
func NewTokenStore(path string) *TokenStore {
	if path == "" {
		path = DefaultTokenStorePath()
	}
	return &TokenStore{path: path}
}

func (s *TokenStore) loadAllLocked() map[string]TokenRecord {
	raw, err := os.ReadFile(s.path)
	if err != nil {
		return map[string]TokenRecord{}
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil {
		return map[string]TokenRecord{}
	}
	out := make(map[string]TokenRecord, len(m))
	for k, v := range m {
		var rec TokenRecord
		if err := json.Unmarshal(v, &rec); err != nil || rec.Key == "" || rec.Tok == "" {
			continue
		}
		for i, a := range rec.Addresses {
			rec.Addresses[i] = strings.TrimPrefix(a, "@")
		}
		out[k] = rec
	}
	return out
}

func (s *TokenStore) saveAllLocked(records map[string]TokenRecord) error {
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return err
	}
	serializable := make(map[string]TokenRecord, len(records))
	for k, rec := range records {
		cp := rec
		if len(rec.Addresses) > 0 {
			cp.Addresses = make([]string, len(rec.Addresses))
			for i, a := range rec.Addresses {
				if strings.HasPrefix(a, "@") {
					cp.Addresses[i] = a
				} else {
					cp.Addresses[i] = "@" + a
				}
			}
		}
		serializable[k] = cp
	}
	data, err := json.MarshalIndent(serializable, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.path)
}

// LoadKey retrieves the 32-byte pairing key for deviceID (or address fallback).
func (s *TokenStore) LoadKey(deviceID string) ([]byte, TokenRecord, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	all := s.loadAllLocked()
	rec, ok := all["device:"+deviceID]
	if !ok {
		rec, ok = all[deviceID]
	}
	if !ok {
		return nil, TokenRecord{}, false
	}
	key, err := hex.DecodeString(rec.Key)
	if err != nil || len(key) != 32 {
		return nil, TokenRecord{}, false
	}
	return key, rec, true
}

// SaveKey stores the pairing key for deviceID and remembers endpoint as most recent.
func (s *TokenStore) SaveKey(deviceID, deviceName, endpoint string, key []byte) error {
	if len(key) != 32 {
		return errors.New("pairing key must be 32 bytes")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	all := s.loadAllLocked()
	storeKey := "device:" + deviceID
	prev := all[storeKey]

	addrs := make([]string, 0, 5)
	if endpoint != "" {
		addrs = append(addrs, strings.TrimPrefix(endpoint, "@"))
	}
	for _, a := range prev.Addresses {
		a = strings.TrimPrefix(a, "@")
		if a != "" && a != endpoint && len(addrs) < 5 {
			addrs = append(addrs, a)
		}
	}

	all[storeKey] = TokenRecord{
		Key:        hex.EncodeToString(key),
		Tok:        TokenID(key),
		DeviceID:   deviceID,
		DeviceName: deviceName,
		Addresses:  addrs,
	}
	return s.saveAllLocked(all)
}

// List returns all saved device token records keyed by device ID.
func (s *TokenStore) List() map[string]TokenRecord {
	s.mu.Lock()
	defer s.mu.Unlock()

	all := s.loadAllLocked()
	out := make(map[string]TokenRecord)
	for k, rec := range all {
		id := rec.DeviceID
		if id == "" {
			id = strings.TrimPrefix(k, "device:")
		}
		if id != "" {
			out[id] = rec
		}
	}
	return out
}

// OperatorIdentity holds the desktop/operator's persistent X25519 key used for
// Relay pre-approved enrollment links (compatible with ~/.loopctrl/relay_operator.json).
type OperatorIdentity struct {
	Name  string `json:"name"`
	Priv  string `json:"priv"`
	KeyID string `json:"key_id"`
}

// DefaultOperatorPath returns ~/.loopctrl/relay_operator.json.
func DefaultOperatorPath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "relay_operator.json"
	}
	return filepath.Join(home, ".loopctrl", "relay_operator.json")
}

// LoadOrCreateOperator loads or generates the operator X25519 identity.
func LoadOrCreateOperator(path, name string) (OperatorIdentity, *ecdh.PrivateKey, error) {
	if path == "" {
		path = DefaultOperatorPath()
	}
	if raw, err := os.ReadFile(path); err == nil {
		var id OperatorIdentity
		if json.Unmarshal(raw, &id) == nil && id.Priv != "" {
			if privBytes, err := hex.DecodeString(id.Priv); err == nil {
				if priv, err := ecdh.X25519().NewPrivateKey(privBytes); err == nil {
					if name != "" && name != id.Name {
						id.Name = name
						_ = writePrivateJSON(path, id)
					}
					if id.KeyID == "" {
						id.KeyID = KeyID(priv.PublicKey().Bytes())
					}
					return id, priv, nil
				}
			}
		}
	}
	priv, err := GenerateX25519Key()
	if err != nil {
		return OperatorIdentity{}, nil, err
	}
	if name == "" {
		name = "LoopCtrl Desktop"
	}
	id := OperatorIdentity{
		Name:  name,
		Priv:  hex.EncodeToString(priv.Bytes()),
		KeyID: KeyID(priv.PublicKey().Bytes()),
	}
	if err := writePrivateJSON(path, id); err != nil {
		return OperatorIdentity{}, nil, err
	}
	return id, priv, nil
}

func writePrivateJSON(path string, v any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
