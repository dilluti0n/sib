# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only
#
# Shared by sib commands. Prepend it to a jq program rather than
# include it: jq looks for modules in the current directory first

# Show control characters other than tab and newline in caret notation
# so printing raw terminal output cannot drive the terminal
def vis:
    gsub("(?<c>[[:cntrl:]])"; .c | explode[0] |
        if . == 9 or . == 10 then [.] | implode
        elif . < 32 then "^" + ([. + 64] | implode)
        elif . == 127 then "^?"
        else "M-^" + ([. - 64] | implode) end);
