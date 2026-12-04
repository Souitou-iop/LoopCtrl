.PHONY: build vet test test-cyh cross check clean

BINARY := bin/loopctrl-desktop

build:
	@mkdir -p bin
	CGO_ENABLED=0 go build -trimpath -o $(BINARY) ./cmd/loopctrl-desktop

vet:
	CGO_ENABLED=0 go vet ./...

test:
	CGO_ENABLED=0 go test -race -count=1 ./...

test-cyh: build
	node --test integrations/cy-horizon/loopctrl-sidecar.test.mjs

cross:
	@mkdir -p dist
	CGO_ENABLED=0 GOOS=darwin  GOARCH=arm64 go build -trimpath -o dist/loopctrl-desktop-darwin-arm64 ./cmd/loopctrl-desktop
	CGO_ENABLED=0 GOOS=darwin  GOARCH=amd64 go build -trimpath -o dist/loopctrl-desktop-darwin-amd64 ./cmd/loopctrl-desktop
	CGO_ENABLED=0 GOOS=linux   GOARCH=amd64 go build -trimpath -o dist/loopctrl-desktop-linux-amd64 ./cmd/loopctrl-desktop
	CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -o dist/loopctrl-desktop-windows-amd64.exe ./cmd/loopctrl-desktop

check: vet test test-cyh cross

clean:
	rm -rf bin dist
