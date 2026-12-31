import Spec.Escape
import Spec.XPath

/-!
Reads one request per line and answers each with one line. Text is in hexadecimal UTF-8.

* `X <document>`: `ok <tree>`, `ok-but-namespaces <tree>`, `no <reason>` or `skip <reason>`
* `D <document>`: makes this the current document, answers nothing
* `P <node> <expression>`: the value of an XPath expression with that node as the context
* `T <string>`, `A <string>`: the string escaped as text, or as an attribute value
-/

open Spec

def hexDigit (n : UInt8) : Char := if n < 10 then Char.ofNat (48 + n.toNat) else Char.ofNat (87 + n.toNat)

def encode (s : String) : String :=
  String.ofList <| s.toUTF8.data.toList.flatMap fun (b : UInt8) => [hexDigit (b >>> 4), hexDigit (b &&& 15)]

partial def bytes : List Char → ByteArray → ByteArray
  | a :: b :: rest, acc =>
    let value (c : Char) : UInt8 := if c.isDigit then (c.toNat - 48).toUInt8 else (c.toNat - 87).toUInt8
    bytes rest (acc.push (value a * 16 + value b))
  | _, acc => acc

def decode (s : String) : Option String := String.fromUTF8? (bytes s.toList .empty)

def judge (input : String) : String :=
  match Xml.parse input with
  | .ok nodes =>
    let verdict := if nodes.all (Xml.namespaceWellFormed [("xml", Xml.xmlNamespace)]) then "ok" else "ok-but-namespaces"
    s!"{verdict} {encode (String.join (nodes.map (·.render)))}"
  | .error (.illFormed why) => s!"no {why}"
  | .error (.outOfScope why) => s!"skip {why}"

partial def main : IO Unit := do
  let stdin ← IO.getStdin
  let stdout ← IO.getStdout
  let rec loop (doc : XPath.Doc) : IO Unit := do
    let line ← stdin.getLine
    if line.isEmpty then return
    let mut doc := doc
    match line.trimAscii.toString.splitOn " " with
    | "X" :: rest =>
      stdout.putStrLn <| match decode (rest.headD "") with
        | some s => judge s
        | none => "no encoding"
    | "D" :: rest =>
      if let some (.ok nodes) := (decode (rest.headD "")).map Xml.parse then doc := XPath.buildDoc nodes
      else doc := XPath.buildDoc []
    | "P" :: node :: rest =>
      stdout.putStrLn (encode (XPath.run doc (node.toNat?.getD 0) ((decode (rest.headD "")).getD "")))
    | "T" :: rest => stdout.putStrLn (encode (String.ofList (Escape.escapeText ((decode (rest.headD "")).getD "").toList)))
    | "A" :: rest => stdout.putStrLn (encode (String.ofList (Escape.escapeAttr ((decode (rest.headD "")).getD "").toList)))
    | _ => stdout.putStrLn "?"
    loop doc
  loop #[]
