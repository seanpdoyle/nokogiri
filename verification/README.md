# Verification against a specification in Lean

Nokogiri's tests say what it did before, and comparing two engines says where they differ, but neither says who is right. The [Lean](https://lean-lang.org) programs in this directory are written to be compared with the W3C recommendations, production by production. They are slow and short, and share no code with either engine.

| | |
|---|---|
| [`Spec/Xml.lean`](Spec/Xml.lean) | XML 1.0 (Fifth Edition) and Namespaces in XML, for documents without a DOCTYPE: is it well-formed, and what is the tree? |
| [`Spec/XPath.lean`](Spec/XPath.lean) | XPath 1.0: lexer, grammar, axes, predicates, conversions and functions, but not variables, the namespace axis or `id()` |
| [`Spec/Escape.lean`](Spec/Escape.lean) | escaping, with proofs |

## What is proven

Lean checks these for every possible string when the program is built:

- `unescape_escapeText`, `unescape_escapeAttr`: reading back an escaped string gives the string.
- `escapeText_safe`, `escapeAttr_safe`: escaped strings contain nothing that is markup, or that normalization would alter.
- `replaceInTurn_eq`: replacing one special character after the other, which is how the Ruby engine escapes text because it is much faster, is the same as escaping character by character.

These are theorems about the algorithm, not about the Ruby code that implements it.

## What is tested

`verify` generates random documents, trees and expressions, and compares what Nokogiri does with what the specification says:

- `documents`: strict parsing accepts what is well-formed and rejects what is not, and builds the right tree. About half of the documents are damaged first.
- `serializer`: a tree built with the API and serialized by Nokogiri means the same tree to the specification's parser.
- `xpath`: expressions have the same value, or are errors in both.

```sh
cd verification && lake build && cd ..
NOKOGIRI_ENGINE=ruby ruby --yjit -Ilib verification/verify --cases 20000
ruby -Ilib verification/verify                      # the native engine
ruby -Ilib verification/verify --seed 7 xpath       # repeatable
```

Differences that are understood are listed in `KNOWN` in `verify`. This found bugs in the Ruby engine that the test suite had not, such as accepting `</>` as an end tag, and two in libxml2.

## What is not covered

Document type declarations and everything that depends on them, encodings other than UTF-8, HTML, validation and XSLT. For HTML5, the html5lib tests in the test suite are a better specification than anything that could be written here. CSS selectors are translated to XPath by code that both engines share.
