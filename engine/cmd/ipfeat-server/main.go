package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"os/signal"
	"syscall"

	"github.com/piqab/ipFeat/engine/server"
)

func run() error {
	config := flag.String("config", "", "ipFeat server configuration")
	check := flag.Bool("check", false, "validate the configuration")
	flag.Parse()
	if *config == "" || flag.NArg() != 0 {
		return errors.New("usage: ipfeat-server -config FILE [-check]")
	}
	data, err := os.ReadFile(*config)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	instance, err := server.Open(ctx, data, *check)
	if err != nil {
		return err
	}
	defer instance.Close()
	if !*check {
		if err := notifyReady(); err != nil {
			return err
		}
		fmt.Println("ipfeat-server ready")
		<-ctx.Done()
	}
	return nil
}

func notifyReady() error {
	socket := os.Getenv("NOTIFY_SOCKET")
	if socket == "" {
		return nil
	}
	conn, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: socket, Net: "unixgram"})
	if err != nil {
		return err
	}
	defer conn.Close()
	_, err = conn.Write([]byte("READY=1"))
	return err
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
