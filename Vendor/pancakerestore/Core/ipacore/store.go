package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/majd/ipatool/v2/pkg/util/operatingsystem"
)

type fileKeychain struct {
	mu   sync.Mutex
	path string
	aead cipher.AEAD
}

func newFileKeychain(path string, key []byte) (*fileKeychain, error) {
	if len(key) != 32 {
		return nil, errors.New("keychain key must be 32 bytes")
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("create keychain cipher: %w", err)
	}

	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("create keychain cipher: %w", err)
	}

	return &fileKeychain{path: path, aead: aead}, nil
}

func (k *fileKeychain) load() (map[string][]byte, error) {
	sealed, err := os.ReadFile(k.path)
	if errors.Is(err, fs.ErrNotExist) {
		return map[string][]byte{}, nil
	}

	if err != nil {
		return nil, fmt.Errorf("read keychain: %w", err)
	}

	items, err := k.open(sealed)
	if err != nil {
		return k.startFresh(err)
	}

	return items, nil
}

func (k *fileKeychain) open(sealed []byte) (map[string][]byte, error) {
	size := k.aead.NonceSize()
	if len(sealed) < size {
		return nil, errors.New("keychain file is damaged")
	}

	plain, err := k.aead.Open(nil, sealed[:size], sealed[size:], nil)
	if err != nil {
		return nil, errors.New("keychain file could not be decrypted")
	}

	items := map[string][]byte{}
	if err := json.Unmarshal(plain, &items); err != nil {
		return nil, fmt.Errorf("decode keychain: %w", err)
	}

	return items, nil
}

func (k *fileKeychain) startFresh(reason error) (map[string][]byte, error) {
	if err := os.Rename(k.path, k.path+".unreadable"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Errorf("%v; could not set it aside: %w", reason, err)
	}

	logWarn("%v; Sign in again.", reason)

	return map[string][]byte{}, nil
}

func (k *fileKeychain) save(items map[string][]byte) error {
	plain, err := json.Marshal(items)
	if err != nil {
		return fmt.Errorf("encode keychain: %w", err)
	}

	nonce := make([]byte, k.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return fmt.Errorf("create keychain nonce: %w", err)
	}

	sealed := k.aead.Seal(nonce, nonce, plain, nil)
	temporary := k.path + ".tmp"

	if err := os.WriteFile(temporary, sealed, 0o600); err != nil {
		return fmt.Errorf("write keychain: %w", err)
	}

	return os.Rename(temporary, k.path)
}

func (k *fileKeychain) Get(key string) ([]byte, error) {
	k.mu.Lock()
	defer k.mu.Unlock()

	items, err := k.load()
	if err != nil {
		return nil, err
	}

	value, ok := items[key]
	if !ok {
		return nil, fmt.Errorf("keychain item %q: %w", key, fs.ErrNotExist)
	}

	return value, nil
}

func (k *fileKeychain) Set(key string, data []byte) error {
	k.mu.Lock()
	defer k.mu.Unlock()

	items, err := k.load()
	if err != nil {
		return err
	}

	items[key] = append([]byte(nil), data...)

	return k.save(items)
}

func (k *fileKeychain) Remove(key string) error {
	k.mu.Lock()
	defer k.mu.Unlock()

	items, err := k.load()
	if err != nil {
		return err
	}

	if _, ok := items[key]; !ok {
		return fmt.Errorf("keychain item %q: %w", key, fs.ErrNotExist)
	}

	delete(items, key)

	return k.save(items)
}

func (k *fileKeychain) wipe() error {
	k.mu.Lock()
	defer k.mu.Unlock()

	err := os.Remove(k.path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}

	return err
}

type deviceMachine struct {
	home    string
	address string
}

func newDeviceMachine(stateDirectory string, os operatingsystem.OperatingSystem) (*deviceMachine, error) {
	path := filepath.Join(stateDirectory, "machine-address")

	if data, err := osReadFile(path); err == nil {
		address := strings.TrimSpace(string(data))
		if _, err := net.ParseMAC(address); err == nil {
			return &deviceMachine{home: os.Getenv("HOME"), address: address}, nil
		}
	}

	raw := make([]byte, 6)
	if _, err := rand.Read(raw); err != nil {
		return nil, fmt.Errorf("create hardware address: %w", err)
	}

	raw[0] &^= 0x03

	parts := make([]string, len(raw))
	for i, b := range raw {
		parts[i] = hex.EncodeToString([]byte{b})
	}

	address := strings.Join(parts, ":")
	if err := osWriteFile(path, []byte(address), 0o600); err != nil {
		return nil, fmt.Errorf("save hardware address: %w", err)
	}

	return &deviceMachine{home: os.Getenv("HOME"), address: address}, nil
}

func (m *deviceMachine) MacAddress() (string, error) { return m.address, nil }

func (m *deviceMachine) HomeDirectory() string { return m.home }

func (*deviceMachine) ReadPassword(int) ([]byte, error) {
	return nil, errors.New("password prompts are not available in the app")
}

var (
	osReadFile  = os.ReadFile
	osWriteFile = os.WriteFile
)
