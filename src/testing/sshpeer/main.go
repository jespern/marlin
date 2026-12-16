// Test-only OpenSSH ProxyCommand. Each invocation accepts a single encrypted
// session on stdio. No listening port, user config, agent, or shell execution.
package main

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"

	"golang.org/x/crypto/ssh"
)

func setup() error {
	for _, name := range []string{"host", "client"} {
		if err := exec.Command("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", name).Run(); err != nil {
			return err
		}
	}
	host, err := os.ReadFile("host.pub")
	if err != nil {
		return err
	}
	if err := os.WriteFile("known_hosts", append([]byte("sleep-test "), host...), 0600); err != nil {
		return err
	}
	return os.WriteFile("config", []byte(`Host *
    ProxyCommand "$MARLIN_TEST_PEER"
    UserKnownHostsFile known_hosts
    GlobalKnownHostsFile /dev/null
    StrictHostKeyChecking yes
    IdentityFile client
    IdentitiesOnly yes
    IdentityAgent none
`), 0600)
}

func serve() error {
	key, err := os.ReadFile("host")
	if err != nil {
		return err
	}
	host, err := ssh.ParsePrivateKey(key)
	if err != nil {
		return err
	}
	pub, err := os.ReadFile("client.pub")
	if err != nil {
		return err
	}
	client, _, _, _, err := ssh.ParseAuthorizedKey(pub)
	if err != nil {
		return err
	}
	config := &ssh.ServerConfig{PublicKeyCallback: func(_ ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if !bytes.Equal(k.Marshal(), client.Marshal()) {
			return nil, os.ErrPermission
		}
		return nil, nil
	}}
	config.AddHostKey(host)

	// The test releases each login separately. Closing the control socket
	// severs the encrypted stream, including during an active turn.
	control, err := net.Dial("unix", "control")
	if err != nil {
		return err
	}
	defer control.Close()
	if _, err = io.ReadFull(control, make([]byte, 1)); err != nil {
		return err
	}
	peer, wire := net.Pipe()
	defer peer.Close()
	defer wire.Close()
	go func() { io.Copy(wire, os.Stdin); wire.Close() }()
	go func() { io.Copy(os.Stdout, wire); wire.Close() }()
	go func() { io.Copy(io.Discard, control); wire.Close() }()

	conn, chans, requests, err := ssh.NewServerConn(peer, config)
	if err != nil {
		return err
	}
	defer conn.Close()
	go ssh.DiscardRequests(requests)
	ch, ok := <-chans
	if !ok || ch.ChannelType() != "session" {
		return fmt.Errorf("expected session channel")
	}
	stream, reqs, err := ch.Accept()
	if err != nil {
		return err
	}
	defer stream.Close()
	for r := range reqs {
		if r.Type != "exec" {
			r.Reply(false, nil)
			continue
		}
		var payload struct{ Command string }
		if ssh.Unmarshal(r.Payload, &payload) != nil || !strings.Contains(payload.Command, "_pipe") {
			return fmt.Errorf("expected remote bridge")
		}
		// Never execute the received command. Only run the test artifact.
		cmd := exec.Command(os.Getenv("MARLIN_TEST_BIN"), "_pipe")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = stream, stream, stream.Stderr()
		if err := cmd.Start(); err != nil {
			return err
		}
		r.Reply(true, nil)
		go ssh.DiscardRequests(reqs)
		return cmd.Wait()
	}
	return fmt.Errorf("missing exec request")
}

func main() {
	var err error
	if len(os.Args) == 2 && os.Args[1] == "setup" {
		err = setup()
	} else {
		err = serve()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
