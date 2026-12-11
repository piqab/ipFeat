package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/piqab/ipFeat/engine"
)

func run() error {
	if len(os.Args) != 2 {
		return errors.New("usage: ipfeat-deploy <server-archives-directory>; configuration is read from stdin")
	}
	var request engine.ServerInstallRequest
	if err := json.NewDecoder(io.LimitReader(os.Stdin, 16384)).Decode(&request); err != nil {
		return errors.New("Invalid server installation request")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	dialer := &net.Dialer{Timeout: 20 * time.Second}
	result, err := engine.InstallServer(ctx, request, func(arch string) ([]byte, error) {
		return os.ReadFile(filepath.Join(os.Args[1], "ipfeat-server-linux-"+arch+".gz"))
	}, dialer.DialContext)
	if err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(result)
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
