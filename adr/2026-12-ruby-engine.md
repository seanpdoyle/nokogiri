
# 2026-12 An experimental engine written in Ruby

## Status

Proposed. Opt-in, experimental, and CRuby only. The native engine is unchanged and remains the default.

## Context

Nokogiri's CRuby implementation is a C extension around libxml2, libxslt and libgumbo. That costs us native gems for every platform, security releases that follow upstream's, a complicated memory model (see [the 2023-04 ADR](2023-04-libxml-memory-management.md)), and a trip across the language boundary, with strings copied each way, whenever an application touches a node.

Ruby 4.1 has two JIT compilers that can make parsers written in Ruby fast. This asks how far that goes: can an engine in plain Ruby replace all of the native code, and what would it cost?

## Decision

`NOKOGIRI_ENGINE=ruby` loads `lib/nokogiri/pure.rb` instead of the C extension. It defines the same classes and methods as the extension does, so everything above that line is shared, including the CSS compiler, the builders and the decorators.

- **Nodes are Ruby objects** that link to each other directly. There are no wrappers, no node cache and no finalizers.
- **Parsing, serializing and transcoding** use core classes (`String`, `StringScanner`, `Encoding`). Those are written in C themselves, but there is no foreign document or parser on the other side of them.
- **Behavior follows libxml2 v2.14.6 and libxslt v1.1.43**, down to error messages. The engine reports those versions, because that is what applications and our own tests want to know when they look: which behavior to expect. `Nokogiri::ENGINE` and `Nokogiri::VERSION_INFO["nokogiri"]["engine"]` say what is really running.
- The code was written from the specifications and from Nokogiri's own bindings. The sources of libxml2 and libxslt (MIT) and gumbo (Apache 2.0) were consulted for behavior that is not specified.

It requires Ruby 3.4, and has only been tested with 4.1.0 on Linux (aarch64).

## Results

### Correctness

The test suite passes with the interpreter, with YJIT and with ZJIT. Three tests do not apply and are skipped or not defined: two look into the C extension's node cache, and one measures documents with `ObjectSpace.memsize_of`, which cannot see beyond a single Ruby object.

Beyond our tests, the engines were compared with each other on generated input, on the html5lib tests, and on the schemas and stylesheets that libxml2 and libxslt are tested with. What is known to differ:

- HTML4 parse errors have different column numbers, because libxml2 does not count all characters.
- Some validation and XSLT messages are worded or ordered differently, and a few of libxslt's repeated messages are not repeated.
- libxml2 overlooks content after the document element if there was any error before it. The Ruby engine reports it.
- `following::` and `preceding::` from an attribute include the content of its element, as XPath says. libxml2 omits it.
- `sort` with `lang` in XSLT does not know the locale's collation.

[`verification/`](../verification/README.md) compares both engines with an executable specification written in Lean.

### Speed

Measured with `scripts/pure/benchmark --compare` and Ruby 4.1.0. Milliseconds, fastest of several batches.

| milliseconds | native | ruby | ruby --yjit | ruby --zjit | yjit / native | objects (native, ruby) |
|---|---:|---:|---:|---:|---:|---:|
| parse XML (743 KB) | 6.480 | 39.762 | 18.301 | 17.733 | 2.8x | 9, 123946 |
| parse XML (small) | 0.004 | 0.016 | 0.008 | 0.007 | 1.7x | 9, 52 |
| parse HTML4 (151 KB) | 1.867 | 12.260 | 6.417 | 6.163 | 3.4x | 9, 39006 |
| parse HTML5 (151 KB) | 4.258 | 14.085 | 7.745 | 7.108 | 1.8x | 14, 40549 |
| parse HTML4 fragment (small) | 0.015 | 0.057 | 0.019 | 0.020 | 1.3x | 50, 135 |
| parse HTML5 fragment (small) | 0.009 | 0.032 | 0.015 | 0.014 | 1.6x | 21, 94 |
| SAX (no-op handler) | 15.485 | 49.624 | 24.930 | 27.242 | 1.6x | 215799, 269602 |
| Reader | 8.019 | 65.416 | 25.571 | 24.845 | 3.2x | 6, 170394 |
| to_xml | 2.001 | 14.706 | 6.361 | 6.747 | 3.2x | 200, 41304 |
| to_xml (US-ASCII) | 2.515 | 19.254 | 11.937 | 11.797 | 4.7x | 199, 47907 |
| to_xml (UTF-16) | 6.056 | 19.979 | 12.481 | 12.471 | 2.1x | 362, 41304 |
| to_html (HTML4) | 1.023 | 6.431 | 2.514 | 2.287 | 2.5x | 52, 13715 |
| to_html (HTML5) | 1.228 | 3.844 | 2.082 | 2.072 | 1.7x | 14, 12139 |
| canonicalize | 4.259 | 16.545 | 8.119 | 7.462 | 1.9x | 191, 74305 |
| inner_text | 0.187 | 3.609 | 0.489 | 0.487 | 2.6x | 1, 1 |
| XPath //c:title | 0.143 | 3.075 | 0.308 | 0.374 | 2.2x | 10, 20 |
| XPath with predicate | 0.934 | 6.170 | 1.193 | 1.197 | 1.3x | 10, 10027 |
| CSS tr.odd td > a | 2.857 | 4.037 | 0.789 | 1.751 | 0.3x | 17, 8300 |
| walk, read and write | 0.556 | 2.369 | 0.729 | 0.564 | 1.3x | 1502, 13502 |
| parse, visit all, to_xml | 25.152 | 68.829 | 26.117 | 28.274 | 1.0x | 90219, 232758 |
| XSLT | 1.130 | 8.214 | 1.594 | 1.283 | 1.4x | 9, 13099 |

- With YJIT, parsing takes 1.3 to 3.4 times as long as native code, and serializing 1.7 to 4.7 times. The native parsing figures do not include the Ruby objects that are created for nodes when they are first used.
- As soon as an application visits the nodes, the difference disappears. Parsing a document, visiting every node and serializing it again takes the same time, because the native engine has to wrap each node in a Ruby object.
- Without a JIT, most things take two to four times as long again, and some XPath queries ten.
- A parsed document takes about as much memory as with libxml2: 4.4 MB rather than 4.6 MB for 743 KB of XML.

## Consequences

- There is a second implementation of everything the C extension does, almost 29,000 lines of it. Per `AGENTS.md`, CRuby and JRuby already need parity; this would be a third. Until that is settled, nothing but `NOKOGIRI_ENGINE` should lead to it.
- It is not a security boundary that has seen years of fuzzing. It cannot corrupt memory, but it can have quadratic behavior or accept what it should not.
- It does not remove the dependency on libxml2 for anybody who does not opt in. Before that could be considered, it would need CI on all supported platforms, real-world use, and somebody committed to maintaining it.
