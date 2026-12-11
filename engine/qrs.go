package engine

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"io"
	"strings"
	"unicode/utf8"
)

const (
	qrsPrefix       = "https://qrss.netlify.app/#"
	sliceSize       = 500
	maxSlices       = 10000
	maxProfileBytes = 5_000_000
)

var errInvalidQRS = errors.New("invalid ipFeat QRS data")

// QRSReader collects the systematic and adjacent parity frames emitted by ipFeat.
// It decodes the text from a QR reader locally. The URL prefix is a format marker.
type QRSReader struct {
	count, size int
	checksum    uint32
	slices      map[int][]byte
	parity      map[int][]byte
}

func (r *QRSReader) Add(text string) error {
	payload, ok := strings.CutPrefix(strings.TrimSpace(text), qrsPrefix)
	if !ok || len(payload) > 704 {
		return errInvalidQRS
	}
	frame, err := base64.StdEncoding.Strict().DecodeString(payload)
	if err != nil || len(frame) < 20 {
		return errInvalidQRS
	}
	degree := int(binary.LittleEndian.Uint32(frame))
	if degree != 1 && degree != 2 || len(frame) != 16+4*degree+sliceSize {
		return errInvalidQRS
	}
	header := frame[4+4*degree:]
	count := int(binary.LittleEndian.Uint32(header))
	size := int(binary.LittleEndian.Uint32(header[4:]))
	checksum := binary.LittleEndian.Uint32(header[8:])
	index := int(binary.LittleEndian.Uint32(frame[4:]))
	if count < 1 || count > maxSlices || index < 0 || index >= count ||
		size <= (count-1)*sliceSize || size > count*sliceSize {
		return errInvalidQRS
	}
	if degree == 2 && (count < 2 || int(binary.LittleEndian.Uint32(frame[8:])) != (index+1)%count) {
		return errInvalidQRS
	}
	if r.slices == nil {
		r.count, r.size, r.checksum = count, size, checksum
		r.slices, r.parity = make(map[int][]byte), make(map[int][]byte)
	} else if r.count != count || r.size != size || r.checksum != checksum {
		return errors.New("QRS frames belong to different profiles")
	}
	target := r.slices
	if degree == 2 {
		target = r.parity
	}
	data := header[12:]
	if prior, exists := target[index]; exists && !bytes.Equal(prior, data) {
		return errInvalidQRS
	}
	target[index] = data
	if degree == 2 && r.slices[index] == nil {
		index = (index + 1) % count
	}
	r.recover(index)
	return nil
}

func (r *QRSReader) recover(start int) {
	if r.slices[start] == nil {
		return
	}
	for _, step := range []int{1, -1} {
		current := start
		for {
			next := (current + r.count + step) % r.count
			edge := current
			if step < 0 {
				edge = next
			}
			parity := r.parity[edge]
			if parity == nil || r.slices[next] != nil {
				break
			}
			data := make([]byte, sliceSize)
			for i, value := range r.slices[current] {
				data[i] = value ^ parity[i]
			}
			r.slices[next] = data
			current = next
		}
	}
}

func (r *QRSReader) Profile() (Profile, error) {
	name, configuration, err := r.Configuration()
	if err != nil {
		return Profile{}, err
	}
	return ImportSingBoxProfile(name, []byte(configuration))
}

func (r *QRSReader) Progress() (received, total int) {
	return len(r.slices), r.count
}

// Configuration returns the original client JSON, including protocol-specific settings.
func (r *QRSReader) Configuration() (string, string, error) {
	if r.count == 0 || len(r.slices) != r.count {
		return "", "", errors.New("QRS is incomplete")
	}
	packed := make([]byte, 0, r.count*sliceSize)
	for index := 0; index < r.count; index++ {
		packed = append(packed, r.slices[index]...)
	}
	reader, err := zlib.NewReader(bytes.NewReader(packed[:r.size]))
	if err != nil {
		return "", "", errInvalidQRS
	}
	defer reader.Close()
	file, err := io.ReadAll(io.LimitReader(reader, maxProfileBytes+4097))
	if err != nil || len(file) > maxProfileBytes+4096 || crc32.ChecksumIEEE(file)^uint32(r.count) != r.checksum {
		return "", "", errInvalidQRS
	}
	buf := bytes.NewReader(file)
	metadata, err := readField(buf, binary.BigEndian, 4096)
	if err != nil || len(metadata) == 0 {
		return "", "", errInvalidQRS
	}
	binaryProfile, err := readField(buf, binary.BigEndian, maxProfileBytes)
	if err != nil || buf.Len() != 0 || len(binaryProfile) < 2 || binaryProfile[0] != 3 || binaryProfile[1] != 1 {
		return "", "", errInvalidQRS
	}
	unpacked, err := gzip.NewReader(bytes.NewReader(binaryProfile[2:]))
	if err != nil {
		return "", "", errInvalidQRS
	}
	defer unpacked.Close()
	data, err := io.ReadAll(io.LimitReader(unpacked, maxProfileBytes+1))
	if err != nil || len(data) > maxProfileBytes {
		return "", "", errInvalidQRS
	}
	buf = bytes.NewReader(data)
	name, err := readString(buf, 256)
	if err != nil {
		return "", "", errInvalidQRS
	}
	var profileType uint32
	if binary.Read(buf, binary.BigEndian, &profileType) != nil || profileType != 0 {
		return "", "", errors.New("QRS does not contain a local profile")
	}
	config, err := readString(buf, maxProfileBytes)
	if err != nil || buf.Len() != 0 {
		return "", "", errInvalidQRS
	}
	return name, config, nil
}

func readField(data *bytes.Reader, order binary.ByteOrder, max int) ([]byte, error) {
	var length uint32
	if binary.Read(data, order, &length) != nil || uint64(length) > uint64(max) || uint64(length) > uint64(data.Len()) {
		return nil, errInvalidQRS
	}
	field := make([]byte, length)
	_, err := io.ReadFull(data, field)
	return field, err
}

func readString(data *bytes.Reader, max int) (string, error) {
	length, err := binary.ReadUvarint(data)
	if err != nil || length > uint64(max) || length > uint64(data.Len()) {
		return "", errInvalidQRS
	}
	field := make([]byte, length)
	if _, err := io.ReadFull(data, field); err != nil || !utf8.Valid(field) {
		return "", errInvalidQRS
	}
	return string(field), nil
}
