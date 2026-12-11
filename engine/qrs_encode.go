package engine

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"hash/crc32"
	"unicode/utf8"
)

// EncodeQRS emits the same local-profile format as the ipFeat macOS exporter.
func EncodeQRS(name, configuration string) ([]string, error) {
	if len(name) > 256 || !utf8.ValidString(name) || !utf8.ValidString(configuration) ||
		len(configuration) > maxProfileBytes || configuration == "" {
		return nil, errInvalidQRS
	}
	payload := appendQRSString(nil, name)
	payload = binary.BigEndian.AppendUint32(payload, 0) // Local profile.
	payload = appendQRSString(payload, configuration)
	if len(payload) > maxProfileBytes {
		return nil, errInvalidQRS
	}
	profile, err := compressQRS(append([]byte(nil), 3, 1), payload, true)
	if err != nil {
		return nil, err
	}
	if len(profile) > maxProfileBytes {
		return nil, errInvalidQRS
	}
	metadata := []byte(`{"filename":"ipFeat.bpf","contentType":"application/octet-stream"}`)
	file := binary.BigEndian.AppendUint32(nil, uint32(len(metadata)))
	file = append(file, metadata...)
	file = binary.BigEndian.AppendUint32(file, uint32(len(profile)))
	file = append(file, profile...)
	compressed, err := compressQRS(nil, file, false)
	if err != nil {
		return nil, err
	}
	count := (len(compressed) + sliceSize - 1) / sliceSize
	if count > maxSlices {
		return nil, errInvalidQRS
	}
	checksum := crc32.ChecksumIEEE(file) ^ uint32(count)
	slices := make([]byte, count*sliceSize)
	copy(slices, compressed)
	slice := func(index int) []byte { return slices[index*sliceSize : (index+1)*sliceSize] }
	frame := func(data []byte, indices ...int) string {
		payload := binary.LittleEndian.AppendUint32(nil, uint32(len(indices)))
		for _, index := range indices {
			payload = binary.LittleEndian.AppendUint32(payload, uint32(index))
		}
		payload = binary.LittleEndian.AppendUint32(payload, uint32(count))
		payload = binary.LittleEndian.AppendUint32(payload, uint32(len(compressed)))
		payload = binary.LittleEndian.AppendUint32(payload, checksum)
		payload = append(payload, data...)
		return qrsPrefix + base64.StdEncoding.EncodeToString(payload)
	}

	result := make([]string, 0, count*2)
	for index := range count {
		result = append(result, frame(slice(index), index))
	}
	if count > 1 {
		parity := make([]byte, sliceSize)
		for index := range count {
			next := (index + 1) % count
			for offset, value := range slice(index) {
				parity[offset] = value ^ slice(next)[offset]
			}
			result = append(result, frame(parity, index, next))
		}
	}
	return result, nil
}

func appendQRSString(payload []byte, text string) []byte {
	return append(binary.AppendUvarint(payload, uint64(len(text))), text...)
}

func compressQRS(prefix, payload []byte, profile bool) ([]byte, error) {
	var output bytes.Buffer
	output.Write(prefix)
	var writer interface {
		Write([]byte) (int, error)
		Close() error
	}
	if profile {
		writer = gzip.NewWriter(&output)
	} else {
		writer = zlib.NewWriter(&output)
	}
	if _, err := writer.Write(payload); err != nil {
		_ = writer.Close()
		return nil, err
	}
	if err := writer.Close(); err != nil {
		return nil, err
	}
	return output.Bytes(), nil
}
