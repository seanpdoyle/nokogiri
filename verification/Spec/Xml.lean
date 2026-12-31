/-!
# XML 1.0 (Fifth Edition) without document type declarations

An executable reading of https://www.w3.org/TR/xml/ and https://www.w3.org/TR/xml-names/. Numbers in
brackets are those of the productions. This is written to be compared with the recommendation, not
to be fast. A document with a DOCTYPE is not judged at all.
-/

namespace Spec.Xml

/-- [2] Char -/
def isChar (c : Char) : Bool :=
  let n := c.toNat
  n == 0x9 || n == 0xA || n == 0xD || (0x20 ≤ n && n ≤ 0xD7FF) || (0xE000 ≤ n && n ≤ 0xFFFD) ||
    (0x10000 ≤ n && n ≤ 0x10FFFF)

/-- [3] S -/
def isSpace (c : Char) : Bool := c == ' ' || c == '\t' || c == '\r' || c == '\n'

/-- [4] NameStartChar -/
def isNameStart (c : Char) : Bool :=
  c == ':' || c == '_' || c.isAlpha ||
    [(0xC0, 0xD6), (0xD8, 0xF6), (0xF8, 0x2FF), (0x370, 0x37D), (0x37F, 0x1FFF), (0x200C, 0x200D),
      (0x2070, 0x218F), (0x2C00, 0x2FEF), (0x3001, 0xD7FF), (0xF900, 0xFDCF), (0xFDF0, 0xFFFD),
      (0x10000, 0xEFFFF)].any fun (lo, hi) => lo ≤ c.toNat && c.toNat ≤ hi

/-- [4a] NameChar -/
def isNameChar (c : Char) : Bool :=
  isNameStart c || c == '-' || c == '.' || c.isDigit || c.toNat == 0xB7 ||
    (0x300 ≤ c.toNat && c.toNat ≤ 0x36F) || (0x203F ≤ c.toNat && c.toNat ≤ 0x2040)

inductive Node where
  | element (name : String) (attrs : List (String × String)) (children : List Node)
  | text (value : String)
  | cdata (value : String)
  | comment (value : String)
  | pi (target data : String)
  deriving Inhabited

inductive Failure where
  | illFormed (why : String)
  | outOfScope (why : String)

abbrev Parser := StateT (List Char) (Except Failure)

def bad {α} (why : String) : Parser α := throw (.illFormed why)

def looking (s : String) : Parser Bool := return s.toList.isPrefixOf (← get)

/-- Consumes `s` if the input starts with it. -/
def accept (s : String) : Parser Bool := do
  if ← looking s then
    modify (·.drop s.length)
    return true
  return false

def expect (s : String) : Parser Unit := do
  unless ← accept s do bad s!"expected {s}"

def takeWhile (p : Char → Bool) : Parser String := do
  let input ← get
  set (input.dropWhile p)
  return String.ofList (input.takeWhile p)

def spaces : Parser Bool := return (← takeWhile isSpace) != ""

/-- Everything up to `stop`, which is consumed as well -/
partial def takeUntil (stop : String) (acc : List Char := []) : Parser String := do
  if ← accept stop then return String.ofList acc.reverse
  match ← get with
  | [] => bad s!"missing {stop}"
  | c :: rest => set rest; takeUntil stop (c :: acc)

/-- [5] Name -/
def name : Parser String := do
  match ← get with
  | c :: _ => if isNameStart c then takeWhile isNameChar else bad "name expected"
  | [] => bad "name expected"

def digits (base : Nat) (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldlM (init := 0) fun n c =>
    let d := if c.isDigit then some (c.toNat - 48)
      else if base == 16 && 'a' ≤ c && c ≤ 'f' then some (c.toNat - 87)
      else if base == 16 && 'A' ≤ c && c ≤ 'F' then some (c.toNat - 55)
      else none
    d.map (n * base + ·)

/-- [66] CharRef with [WFC: Legal Character], and [68] EntityRef for the five entities that 4.6
predefines. Without a document type declaration, any other violates [WFC: Entity Declared]. -/
def reference : Parser Char := do
  expect "&"
  if ← accept "#" then
    let base := if ← accept "x" then 16 else 10
    let some n := digits base (← takeWhile (· != ';')) | bad "character reference"
    expect ";"
    unless n.isValidChar && isChar (Char.ofNat n) do bad "reference to an illegal character"
    return Char.ofNat n
  let entity ← name
  expect ";"
  match entity with
  | "amp" => return '&'
  | "lt" => return '<'
  | "gt" => return '>'
  | "apos" => return '\''
  | "quot" => return '"'
  | _ => bad "entity not declared"

/-- [10] AttValue, normalized as 3.3.3 says: white space becomes a space unless it came from a
character reference -/
partial def attValue (quote : Char) (acc : List Char := []) : Parser String := do
  match ← get with
  | [] => bad "attribute value not terminated"
  | '<' :: _ => bad "< in attribute value"
  | '&' :: _ => attValue quote ((← reference) :: acc)
  | c :: rest =>
    set rest
    if c == quote then return String.ofList acc.reverse
    attValue quote ((if isSpace c then ' ' else c) :: acc)

/-- [25] Eq -/
def eq : Parser Unit := do
  _ ← spaces
  expect "="
  _ ← spaces

def quoted : Parser Char := do
  match ← get with
  | c :: rest => if c == '"' || c == '\'' then set rest; return c else bad "quote expected"
  | [] => bad "quote expected"

/-- The (S Attribute)* S? of [40] and [44], with [WFC: Unique Att Spec] -/
partial def attributes (acc : List (String × String) := []) : Parser (List (String × String)) := do
  let space ← spaces
  if (← looking ">") || (← looking "/>") then return acc.reverse
  unless space do bad "white space expected"
  let key ← name
  eq
  let value ← attValue (← quoted)
  if acc.any (·.1 == key) then bad "duplicate attribute"
  attributes ((key, value) :: acc)

/-- [15] Comment -/
def comment : Parser Node := do
  let value ← takeUntil "--"
  expect ">"
  return .comment value

/-- [16] PI and [17] PITarget -/
def processingInstruction : Parser Node := do
  let target ← name
  if target.toLower == "xml" then bad "reserved target"
  if ← accept "?>" then return .pi target ""
  unless ← spaces do bad "white space expected"
  return .pi target (← takeUntil "?>")

def textNode (acc : List Char) (rest : List Node) : List Node :=
  if acc.isEmpty then rest else .text (String.ofList acc.reverse) :: rest

mutual

/-- [39] element with [WFC: Element Type Match], after the "<" -/
partial def element : Parser Node := do
  let tag ← name
  let attrs ← attributes
  if ← accept "/>" then return .element tag attrs []
  expect ">"
  let children ← content
  expect "</"
  unless (← name) == tag do bad "end tag does not match"
  _ ← spaces
  expect ">"
  return .element tag attrs children

/-- [43] content. Consecutive characters and references form one text node. -/
partial def content (chars : List Char := []) (acc : List Node := []) : Parser (List Node) := do
  let done := textNode chars acc
  if ← looking "</" then return done.reverse
  if ← accept "<!--" then content [] ((← comment) :: done)
  else if ← accept "<![CDATA[" then content [] (.cdata (← takeUntil "]]>") :: done)
  else if ← accept "<?" then content [] ((← processingInstruction) :: done)
  else if ← accept "<" then content [] ((← element) :: done)
  else if ← looking "&" then content ((← reference) :: chars) acc
  else if ← looking "]]>" then bad "]]> in content"
  else match ← get with
    | [] => bad "end of input in content"
    | c :: rest => set rest; content (c :: chars) acc

end

/-- [23] XMLDecl, if there is one -/
def declaration : Parser Unit := do
  let input ← get
  unless (← accept "<?xml") && ((← get).head?.map isSpace).getD false do
    set input
    return
  _ ← spaces
  expect "version"
  eq
  let version ← takeUntilQuote (← quoted)
  unless version.startsWith "1." && version.length > 2 && (version.drop 2).all Char.isDigit do bad "version number"
  let mut space ← spaces
  if ← looking "encoding" then
    unless space do bad "white space expected"
    expect "encoding"
    eq
    let encoding ← takeUntilQuote (← quoted)
    unless (encoding.toList.head?.map Char.isAlpha).getD false &&
        encoding.all (fun c => c.isAlphanum || c == '.' || c == '_' || c == '-') do bad "encoding name"
    unless encoding.toUpper == "UTF-8" do throw (.outOfScope "encoding")
    space ← spaces
  if ← looking "standalone" then
    unless space do bad "white space expected"
    expect "standalone"
    eq
    let value ← takeUntilQuote (← quoted)
    unless value == "yes" || value == "no" do bad "standalone"
    _ ← spaces
  expect "?>"
where
  takeUntilQuote (quote : Char) : Parser String := takeUntil quote.toString

/-- [27] Misc* -/
partial def misc (acc : List Node := []) : Parser (List Node) := do
  _ ← spaces
  if ← accept "<!--" then misc ((← comment) :: acc)
  else if ← accept "<?" then misc ((← processingInstruction) :: acc)
  else return acc.reverse

/-- [1] document -/
def document : Parser (List Node) := do
  declaration
  let before ← misc
  if ← looking "<!DOCTYPE" then throw (.outOfScope "document type declaration")
  expect "<"
  let root ← element
  let after ← misc
  unless (← get).isEmpty do bad "content after the document element"
  return before ++ [root] ++ after

/-- 2.11 End-of-Line Handling -/
def normalizeLineEnds : List Char → List Char
  | '\r' :: '\n' :: s => '\n' :: normalizeLineEnds s
  | '\r' :: s => '\n' :: normalizeLineEnds s
  | c :: s => c :: normalizeLineEnds s
  | [] => []

/-- Every production goes back to [2], so a character outside of it is an error wherever it is. -/
def parse (input : String) : Except Failure (List Node) := do
  unless input.all isChar do throw (.illFormed "illegal character")
  let (nodes, _) ← document.run (normalizeLineEnds input.toList)
  return nodes

/-! ## Namespaces in XML 1.0 -/

def xmlNamespace := "http://www.w3.org/XML/1998/namespace"
def xmlnsNamespace := "http://www.w3.org/2000/xmlns/"

abbrev Bindings := List (String × String)

/-- Prefix and local part of a [7] QName, or none -/
def splitQName (qname : String) : Option (String × String) :=
  match qname.splitOn ":" with
  | [l] => some ("", l)
  | [p, l] => if p != "" && (l.toList.head?.map isNameStart).getD false then some (p, l) else none
  | _ => none

def declares (attr : String × String) : Option (String × String) :=
  if attr.1 == "xmlns" then some ("", attr.2)
  else if attr.1.startsWith "xmlns:" then some ((attr.1.drop 6).toString, attr.2)
  else none

def legalDeclaration : String × String → Bool
  | ("xml", uri) => uri == xmlNamespace
  | ("xmlns", _) => false
  | (p, uri) => uri != xmlNamespace && uri != xmlnsNamespace && (p == "" || uri != "")

/-- The namespace name of a QName, "" for none, or nothing if it breaks a constraint -/
def resolve (env : Bindings) (qname : String) (isAttribute : Bool) : Option (String × String) := do
  let (p, l) ← splitQName qname
  if p == "" then return (if isAttribute then "" else (env.lookup "").getD "", l)
  if p == "xmlns" then none
  let uri ← env.lookup p
  return (uri, l)

/-- Whether a tree is namespace-well-formed -/
partial def namespaceWellFormed (env : Bindings) : Node → Bool
  | .element tag attrs children =>
    let decls := attrs.filterMap declares
    let env := decls ++ env
    let plain := attrs.filter fun a => (declares a).isNone
    let names := plain.map fun a => resolve env a.1 true
    attrs.all (fun a => (splitQName a.1).isSome) && decls.all legalDeclaration &&
      (resolve env tag false).isSome && names.all Option.isSome && names.eraseDups.length == names.length &&
      children.all (namespaceWellFormed env)
  | .pi target _ => !target.contains ':'
  | _ => true

/-- A rendering of a tree that is easy to produce from Ruby too. Namespace declarations come first,
in order of their prefixes, because the DOM does not say where they were among the attributes. -/
partial def Node.render : Node → String
  | .element tag attrs children =>
    let decls := (attrs.filterMap declares).mergeSort fun a b => a.1 ≤ b.1
    let plain := attrs.filter fun a => (declares a).isNone
    s!"\x01E{tag}" ++ String.join (decls.map fun (p, u) => s!"\x01N{p}\x02{u}") ++
      String.join (plain.map fun (n, v) => s!"\x01A{n}\x02{v}") ++ String.join (children.map render) ++ "\x01/"
  | .text value => s!"\x01T{value}"
  | .cdata value => s!"\x01D{value}"
  | .comment value => s!"\x01C{value}"
  | .pi target data => s!"\x01P{target}\x02{data}"

end Spec.Xml
