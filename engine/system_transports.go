package engine

import (
	"context"
	"encoding/json"
	"errors"
	"net"

	"github.com/sagernet/sing/common/control"
	M "github.com/sagernet/sing/common/metadata"
)

var errUnsupportedNetwork = errors.New("outbound does not support this transport")

type systemTransports interface {
	routes() map[string]bool
	errors() map[string]error
	start(control.InterfaceFinder, control.Func) error
	dial(context.Context, string, string, M.Socksaddr) (net.Conn, error)
	close()
}

func describeOutbound(data json.RawMessage) (tag, kind string, err error) {
	var header struct {
		Tag  string `json:"tag"`
		Type string `json:"type"`
	}
	err = json.Unmarshal(data, &header)
	return header.Tag, header.Type, err
}
