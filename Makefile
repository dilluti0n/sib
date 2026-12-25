PREFIX := /usr/local
MANDIR := ${PREFIX}/share/man

SIB = $(filter-out %.tar.gz sib-oauth, $(wildcard sib-*)) sib
PLM = $(wildcard plm-*)
LIB = $(wildcard *.jq)
GIT_VERSION = $(if $(wildcard .git),$(shell git describe --always --dirty 2>/dev/null))
VERSION = $(or $(patsubst v%,%,$(GIT_VERSION)),$(shell cat VERSION))
PN = sib-${VERSION}
LINT = $(shell awk 'FNR == 1 && /^\043!.*[\/ ](ba)?sh$$/ { print FILENAME }' \
	$(SIB) $(PLM) tools/*)
T = $(sort $(wildcard t/t[0-9]*.sh))
RST = $(wildcard Documentation/*.rst)
RST2MAN = $(shell command -v rst2man 2>/dev/null)
MAN_SRC = $(patsubst %.rst,%,$(wildcard Documentation/*.[1-9].rst))
# A tarball ships the built pages without their .rst
MAN = $(sort ${MAN_SRC} $(wildcard Documentation/*.[1-9]))

all: sibwebd sib-oauth $(if ${RST2MAN},doc)

sib-oauth:
	${MAKE} -C oauth

sibwebd:
	${MAKE} -C webd

tarball: doc
	rm -rf ${PN}
	mkdir -p ${PN}/Documentation
	cp -Rp ${SIB} ${PLM} ${LIB} tools Makefile README.md COPYING ${PN}
	cp -p ${MAN} ${PN}/Documentation
	${MAKE} -C webd dist DISTDIR=../${PN}/webd
	${MAKE} -C oauth dist DISTDIR=../${PN}/oauth
	echo '${VERSION}' >${PN}/VERSION
	tar -cf ${PN}.tar ${PN}
	gzip -f ${PN}.tar
	rm -rf ${PN}

doc: ${MAN}

# rst2man leaves ~ and ^ to groff, which renders them as accents
%: %.rst
	rst2man --strict $< | sed 's/~/\\(ti/g; s/\^/\\(ha/g; s/^\.SH Name$$/.SH NAME/' >$@

lint:
	shellcheck -S info ${LINT}

GO_DIRS := $(patsubst %/go.mod,%,$(wildcard */go.mod))
GO_LINT := $(addprefix lint-,${GO_DIRS})
GO_FORMAT := $(addprefix format-,${GO_DIRS})
GOLINES = go run github.com/golangci/golines@v0.16.1 -m 100 --base-formatter gofmt

.PHONY: lint-go format-go ${GO_LINT} ${GO_FORMAT}
lint-go: ${GO_LINT}
format-go: ${GO_FORMAT}

${GO_LINT}: lint-%:
	go -C $* vet ./...
	@out=$$(${GOLINES} -l $*) || exit 1; \
	if test -n "$$out"; then echo "$$out"; exit 1; fi

${GO_FORMAT}: format-%:
	${GOLINES} -w $*

lint-pi format-pi:
	${MAKE} -C pi ${@:-pi=}

lint-doc:
	@for f in ${RST}; do echo "rst2html --strict $$f"; \
		rst2html --strict "$$f" >/dev/null || exit 1; done

test: ${T} test-webd test-oauth

test-webd test-oauth:
	${MAKE} -C $(@:test-%=%) test

${T}:
	@bash $@

clean:
	rm -f *.tar.gz ${MAN_SRC}
	${MAKE} -C webd clean
	${MAKE} -C oauth clean

install: sibwebd sib-oauth uninstall $(if ${RST2MAN},doc)
	mkdir -p ${DESTDIR}${PREFIX}/bin ${DESTDIR}${PREFIX}/libexec/sib-core
	cp -R ${SIB} sib-oauth ${PLM} ${LIB} tools ${DESTDIR}${PREFIX}/libexec/sib-core
	echo '${VERSION}' >${DESTDIR}${PREFIX}/libexec/sib-core/VERSION
	ln -sf	../libexec/sib-core/sib ${DESTDIR}${PREFIX}/bin/sib
	chmod 755 ${DESTDIR}${PREFIX}/bin/sib
	cp sibwebd ${DESTDIR}${PREFIX}/bin
	@for m in ${MAN}; do \
		[ -f "$$m" ] || { echo "warning: no rst2man, skipping $$m" >&2; continue; }; \
		d=${DESTDIR}${MANDIR}/man$${m##*.}; \
		mkdir -p "$$d" && cp "$$m" "$$d"; \
	done

uninstall:
	rm -rf -- ${DESTDIR}${PREFIX}/libexec/sib-core
	rm -f -- ${DESTDIR}${PREFIX}/bin/sib ${DESTDIR}${PREFIX}/bin/sibwebd
	for m in ${MAN}; do \
		rm -f -- "${DESTDIR}${MANDIR}/man$${m##*.}/$${m##*/}"; \
	done

.PHONY: all sibwebd sib-oauth install uninstall tarball doc clean lint lint-pi format-pi lint-doc test test-webd test-oauth ${T}
