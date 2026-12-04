package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"sync"
)

// ServeStdio runs one MCP session over newline-delimited JSON-RPC 2.0 on r/w.
// Closing r (EOF) or cancelling ctx automatically closes the gateway Session.
func (s *Server) ServeStdio(ctx context.Context, agentName string, r io.Reader, w io.Writer) error {
	sess := s.gw.OpenSession(agentName, false)
	defer sess.Close()

	var writeMu sync.Mutex
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 0, 64*1024), 16<<20)

	for scanner.Scan() {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		line := bytes.TrimSpace(scanner.Bytes())
		if len(line) == 0 {
			continue
		}

		// Update agent name from initialize clientInfo if provided.
		var probe struct {
			Method string `json:"method"`
			Params struct {
				ClientInfo struct {
					Name string `json:"name"`
				} `json:"clientInfo"`
			} `json:"params"`
		}
		if json.Unmarshal(line, &probe) == nil && probe.Method == "initialize" && probe.Params.ClientInfo.Name != "" {
			// Create a session bound to the declared clientInfo name if we haven't used the old one yet.
			if sess.AgentName() == agentName || agentName == "" {
				sess.Close()
				sess = s.gw.OpenSession(probe.Params.ClientInfo.Name, false)
			}
		}

		resp := s.HandleRPC(ctx, sess, line)
		if resp == nil {
			continue
		}
		encoded, err := json.Marshal(resp)
		if err != nil {
			continue
		}
		encoded = append(encoded, '\n')
		writeMu.Lock()
		_, werr := w.Write(encoded)
		writeMu.Unlock()
		if werr != nil {
			return werr
		}
	}
	return scanner.Err()
}
