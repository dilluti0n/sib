GOLINES = go run github.com/golangci/golines@v0.16.1 -m 100 --base-formatter gofmt

lint:
	go vet .
	out=$$(${GOLINES} -l .) && test -z "$$out"

format:
	${GOLINES} -w .

.PHONY: lint format
