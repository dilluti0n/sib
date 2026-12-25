SRC = $(wildcard *.go) go.mod
BIN = ../sib-oauth

all: $(BIN)

$(BIN): $(SRC) Makefile
	go build -buildvcs=false -trimpath -o $@ .

test:
	go test .

dist:
	mkdir -p "$(DISTDIR)"
	cp -p Makefile $(SRC) "$(DISTDIR)"

clean:
	rm -f $(BIN)

lint format:
	${MAKE} -C .. $@-$(notdir $(CURDIR))

.PHONY: all test dist clean lint format
