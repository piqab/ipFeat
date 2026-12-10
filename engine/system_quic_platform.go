//go:build (darwin && !ios) || android

package engine

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"time"

	"github.com/sagernet/sing/common/buf"
	N "github.com/sagernet/sing/common/network"
)

var quicV1Salt = []byte{0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17, 0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a}
var quicV2Salt = []byte{0x0d, 0xed, 0xe3, 0xde, 0xf7, 0x00, 0xa6, 0xdb, 0x81, 0x93, 0x81, 0xbe, 0x6e, 0x26, 0x9d, 0xcb, 0xf9, 0xbd, 0x2e, 0xd9}

func quicInteger(input *[]byte) (uint64, bool) {
	data := *input
	if len(data) == 0 {
		return 0, false
	}
	length := 1 << (data[0] >> 6)
	if len(data) < length {
		return 0, false
	}
	value := uint64(data[0] & 63)
	for _, part := range data[1:length] {
		value = value<<8 | uint64(part)
	}
	*input = data[length:]
	return value, true
}

func quicInitialLabel(secret []byte, label string, length int) []byte {
	fullLabel := "tls13 " + label
	info := []byte{byte(length >> 8), byte(length), byte(len(fullLabel))}
	info = append(info, fullLabel...)
	info = append(info, 0)
	value, _ := hkdf.Expand(sha256.New, secret, string(info), length)
	return value
}

// Only the public Initial packet protection is removed. Later QUIC packets
// stay encrypted and the original datagrams are forwarded unchanged.
func quicInitial(data []byte) (connection, plaintext []byte, consumed int) {
	if len(data) < 7 || data[0]&0xC0 != 0xC0 {
		return nil, nil, 0
	}
	salt, label, packetType := quicV1Salt, "quic", byte(0)
	switch binary.BigEndian.Uint32(data[1:5]) {
	case 1:
	case 0x6b3343cf:
		salt, label, packetType = quicV2Salt, "quicv2", 1
	default:
		return nil, nil, 0
	}
	if data[0]>>4&3 != packetType {
		return nil, nil, 0
	}
	idLength := int(data[5])
	if idLength == 0 || idLength > 20 || len(data) < 7+idLength {
		return nil, nil, 0
	}
	connection = data[6 : 6+idLength]
	rest := data[6+idLength:]
	sourceID := int(rest[0])
	if sourceID > 20 || len(rest) <= sourceID {
		return nil, nil, 0
	}
	rest = rest[1+sourceID:]
	tokenLength, ok := quicInteger(&rest)
	if !ok || tokenLength > uint64(len(rest)) {
		return nil, nil, 0
	}
	rest = rest[tokenLength:]
	size, ok := quicInteger(&rest)
	if !ok || size > uint64(len(rest)) || size < 20 {
		return nil, nil, 0
	}
	headerLength := len(data) - len(rest)
	initial, _ := hkdf.Extract(sha256.New, connection, salt)
	clientSecret := quicInitialLabel(initial, "client in", 32)
	hp, _ := aes.NewCipher(quicInitialLabel(clientSecret, label+" hp", 16))
	var mask [16]byte
	hp.Encrypt(mask[:], rest[4:20])
	unmasked := data[0] ^ (mask[0] & 15)
	numberLength := int(unmasked&3) + 1
	header := bytes.Clone(data[:headerLength+numberLength])
	header[0] = unmasked
	var number uint64
	for i := 0; i < numberLength; i++ {
		header[headerLength+i] ^= mask[i+1]
		number = number<<8 | uint64(header[headerLength+i])
	}
	block, _ := aes.NewCipher(quicInitialLabel(clientSecret, label+" key", 16))
	aead, _ := cipher.NewGCM(block)
	nonce := quicInitialLabel(clientSecret, label+" iv", 12)
	for i := 0; i < 8; i++ {
		nonce[11-i] ^= byte(number >> (8 * i))
	}
	plaintext, err := aead.Open(nil, nonce, rest[numberLength:size], header)
	if err != nil {
		return nil, nil, 0
	}
	return connection, plaintext, headerLength + int(size)
}

type quicHello struct {
	hello         [16 * 1024]byte
	received      [16 * 1024]bool
	contiguous    int
	destinationID []byte
}

func (hello *quicHello) accept(ctx context.Context, packet []byte) (string, bool) {
	for len(packet) > 0 {
		id, frames, consumed := quicInitial(packet)
		if consumed == 0 {
			break
		}
		packet = packet[consumed:]
		if hello.destinationID == nil {
			hello.destinationID = bytes.Clone(id)
		}
		if !bytes.Equal(id, hello.destinationID) {
			continue
		}
		hello.addFrames(frames)
	}
	for hello.contiguous < len(hello.hello) && hello.received[hello.contiguous] {
		hello.contiguous++
	}
	if hello.contiguous < 4 {
		return "", hello.destinationID != nil
	}
	length := 4 + (int(hello.hello[1])<<16 | int(hello.hello[2])<<8 | int(hello.hello[3]))
	if length > len(hello.hello) || hello.hello[0] != 1 {
		return "", false
	}
	if length > hello.contiguous {
		return "", true
	}
	record := []byte{22, 3, 1, byte(length >> 8), byte(length)}
	record = append(record, hello.hello[:length]...)
	return readTLSName(ctx, bytes.NewReader(record)), false
}

func (hello *quicHello) addFrames(frames []byte) {
	for len(frames) > 0 {
		kind, ok := quicInteger(&frames)
		if !ok {
			return
		}
		switch kind {
		case 0, 1:
			continue // PADDING and PING
		case 2, 3: // ACK and ACK_ECN
			for i := 0; i < 2; i++ {
				if _, ok := quicInteger(&frames); !ok {
					return
				}
			}
			count, ok := quicInteger(&frames)
			if !ok || count > uint64(len(frames)/2) {
				return
			}
			fields := 1 + 2*int(count)
			if kind == 3 {
				fields += 3
			}
			for i := 0; i < fields; i++ {
				if _, ok := quicInteger(&frames); !ok {
					return
				}
			}
		case 6: // CRYPTO
			offset, ok := quicInteger(&frames)
			if !ok {
				return
			}
			size, ok := quicInteger(&frames)
			if !ok || size > uint64(len(frames)) || offset > uint64(len(hello.hello)) ||
				size > uint64(len(hello.hello))-offset {
				return
			}
			copy(hello.hello[offset:offset+size], frames[:size])
			for i := offset; i < offset+size; i++ {
				hello.received[i] = true
			}
			frames = frames[size:]
		default:
			return
		}
	}
}

func sniffUDPDomain(ctx context.Context, conn N.PacketConn) (string, [][]byte) {
	if err := conn.SetReadDeadline(time.Now().Add(220 * time.Millisecond)); err != nil {
		return "", nil
	}
	defer conn.SetReadDeadline(time.Time{})
	packet := buf.NewSize(65536)
	defer packet.Release()
	var hello quicHello
	var captured [][]byte
	for range 4 {
		packet.Reset()
		if _, err := conn.ReadPacket(packet); err != nil {
			break
		}
		captured = append(captured, bytes.Clone(packet.Bytes()))
		if name, more := hello.accept(ctx, packet.Bytes()); !more {
			return name, captured
		}
	}
	return "", captured
}
