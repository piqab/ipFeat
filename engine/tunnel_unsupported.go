//go:build !darwin || ios

package engine

import (
	"context"
	"errors"
)

func RunTunnel(_ context.Context, _ *Proxy, _ TunnelConfig, _ func() error) error {
	return errors.New("system capture is available on macOS in this build")
}

func CheckTunnelDNS(_ context.Context, _ *Proxy, _ TunnelConfig) error {
	return errors.New("system capture is available on macOS in this build")
}
