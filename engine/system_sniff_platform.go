//go:build (darwin && !ios) || android

package engine

import (
	"bufio"
	"context"
	"crypto/tls"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	singbufio "github.com/sagernet/sing/common/bufio"
)

type sniffedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (conn sniffedConn) Read(data []byte) (int, error) {
	return conn.reader.Read(data)
}

// Peek with a bounded deadline and replay the inspected bytes to the outbound.
func sniffTCPDomain(ctx context.Context, conn net.Conn) (net.Conn, string) {
	reader := bufio.NewReaderSize(conn, 16*1024)
	wrapped := sniffedConn{Conn: conn, reader: reader}
	_ = conn.SetReadDeadline(time.Now().Add(250 * time.Millisecond))
	defer conn.SetReadDeadline(time.Time{})
	first, err := reader.Peek(1)
	if err != nil {
		return wrapped, ""
	}
	if first[0] == 22 {
		for offset := 0; offset < 16*1024-5; {
			header, err := reader.Peek(offset + 5)
			if err != nil || header[offset] != 22 {
				break
			}
			length := int(header[offset+3])<<8 | int(header[offset+4])
			if length == 0 || length > 16*1024-offset-5 {
				break
			}
			offset += 5 + length
			payload, err := reader.Peek(offset)
			if err != nil {
				break
			}
			if host := readTLSName(ctx, strings.NewReader(string(payload))); host != "" {
				return wrapped, host
			}
		}
		return wrapped, ""
	}
	if first[0] < 'A' || first[0] > 'Z' {
		return wrapped, ""
	}
	// Parse headers from the peeked prefix, never consume the stream.
	for n := 1; n <= 4096; n++ {
		prefix, err := reader.Peek(n)
		if err != nil {
			break
		}
		if n >= 4 && string(prefix[n-4:]) == "\r\n\r\n" {
			request, err := http.ReadRequest(bufio.NewReader(strings.NewReader(string(prefix))))
			if err != nil {
				break
			}
			host := request.Host
			if name, _, err := net.SplitHostPort(host); err == nil {
				host = name
			}
			return wrapped, domainKey(host)
		}
	}
	return wrapped, ""
}

func readTLSName(ctx context.Context, reader io.Reader) string {
	host := ""
	_ = tls.Server(singbufio.NewReadOnlyConn(reader), &tls.Config{
		GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			host = domainKey(hello.ServerName)
			return nil, io.EOF
		},
	}).HandshakeContext(ctx)
	return host
}
