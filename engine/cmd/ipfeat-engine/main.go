package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	engine "github.com/piqab/ipFeat/engine"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: ipfeat-engine run -profile FILE | tunnel -profile FILE | import-qrs -output FILE")
	}
	switch args[0] {
	case "run":
		return runProxy(args[1:])
	case "tunnel":
		return runTunnel(args[1:])
	case "import-qrs":
		return importQRS(args[1:])
	default:
		return errors.New("unknown ipFeat engine command")
	}
}

func runTunnel(args []string) error {
	flags := flag.NewFlagSet("tunnel", flag.ContinueOnError)
	path := flags.String("profile", "", "system engine profile")
	check := flags.Bool("check", false, "validate without opening a network interface")
	checkDNS := flags.Bool("check-dns", false, "also verify the resolver without opening a TUN")
	ready := flags.String("ready", "", "readiness marker for the network service")
	policy := flags.String("policy", "", "live system policy document")
	ack := flags.String("policy-ack", "", "applied system policy fingerprint")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *path == "" || flags.NArg() != 0 || (!*check && (*ready == "" || *checkDNS)) {
		return errors.New("usage: ipfeat-engine tunnel -profile FILE (-check [-check-dns] | -ready FILE)")
	}
	file, err := os.Open(*path)
	if err != nil {
		return err
	}
	defer file.Close()
	config, err := engine.ReadTunnelConfig(file)
	if err != nil {
		return err
	}
	if config.PromptSocket != "" && *policy == "" {
		return errors.New("the system profile requires its live policy document")
	}
	config.PolicyPath, config.PolicyAck = *policy, *ack
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	proxy, cleanup, err := engine.PrepareTunnel(ctx, config)
	if err != nil {
		return err
	}
	defer cleanup()
	if *check {
		if *checkDNS {
			return engine.CheckTunnelDNS(ctx, proxy, config)
		}
		return nil
	}
	return engine.RunTunnel(ctx, proxy, config, func() error {
		return publishReadiness(*ready)
	})
}

func publishReadiness(path string) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".ipfeat-native-ready-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, writeErr := fmt.Fprintln(file, os.Getpid())
	if err := errors.Join(writeErr, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func runProxy(args []string) error {
	flags := flag.NewFlagSet("run", flag.ContinueOnError)
	path := flags.String("profile", "", "ipFeat JSON profile")
	qrs := flags.Bool("qrs", false, "read QRS frame text from standard input")
	listen := flags.String("listen", "127.0.0.1:1080", "loopback SOCKS5 address")
	quiet := flags.Bool("quiet", false, "disable connection logs")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if (*path != "") == *qrs || flags.NArg() != 0 {
		return errors.New("usage: ipfeat-engine run (-profile FILE | -qrs) [-listen 127.0.0.1:1080]")
	}
	var profile engine.Profile
	var err error
	if *qrs {
		profile, err = readQRS()
	} else {
		var file *os.File
		file, err = os.Open(*path)
		if err == nil {
			profile, err = engine.ReadProfile(file)
			file.Close()
		}
	}
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	policy, err := engine.OpenPolicy(ctx, ":memory:")
	if err != nil {
		return err
	}
	defer policy.Close()
	if err := policy.Apply(ctx, engine.PolicyUpdate{Upsert: profile.Rules, Order: profile.Priority}, profile.Routes()); err != nil {
		return err
	}
	proxy, err := engine.NewProxy(ctx, policy, profile)
	if err != nil {
		return err
	}
	if !*quiet {
		proxy.OnRoute = func(decision engine.Decision) {
			fmt.Fprintf(os.Stderr, "route=%q layer=%q rule=%q\n", decision.Route, decision.Layer, decision.RuleID)
		}
	}
	host, _, err := net.SplitHostPort(*listen)
	if err != nil || net.ParseIP(host) == nil || !net.ParseIP(host).IsLoopback() {
		return errors.New("listen address must be a numeric loopback address")
	}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	fmt.Fprintln(os.Stdout, listener.Addr())
	return proxy.Serve(ctx, listener)
}

func importQRS(args []string) error {
	flags := flag.NewFlagSet("import-qrs", flag.ContinueOnError)
	path := flags.String("output", "", "destination for the imported profile")
	var images []string
	flags.Func("image", "PNG or JPEG frame; repeat for animated QRS", func(path string) error {
		images = append(images, path)
		return nil
	})
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *path == "" || flags.NArg() != 0 {
		return errors.New("usage: ipfeat-engine import-qrs -output FILE < frames.txt")
	}
	var profile engine.Profile
	var err error
	if len(images) == 0 {
		profile, err = readQRS()
	} else {
		profile, err = readQRSImages(images)
	}
	if err != nil {
		return err
	}
	file, err := os.OpenFile(*path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	err = json.NewEncoder(file).Encode(profile)
	closeErr := file.Close()
	if err := errors.Join(err, closeErr); err != nil {
		_ = os.Remove(*path)
		return err
	}
	return nil
}

func readQRS() (engine.Profile, error) {
	var reader engine.QRSReader
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 1024), 1024)
	for scanner.Scan() {
		if err := reader.Add(scanner.Text()); err != nil {
			return engine.Profile{}, err
		}
	}
	if err := scanner.Err(); err != nil {
		return engine.Profile{}, err
	}
	return reader.Profile()
}

func readQRSImages(paths []string) (engine.Profile, error) {
	var reader engine.QRSReader
	for index, path := range paths {
		image, err := os.Open(path)
		if err != nil {
			return engine.Profile{}, err
		}
		err = reader.AddImage(image)
		image.Close()
		if err != nil {
			return engine.Profile{}, fmt.Errorf("QR image %d: %w", index+1, err)
		}
	}
	return reader.Profile()
}
