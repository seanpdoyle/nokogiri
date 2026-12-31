import Spec.Xml

/-!
# XPath 1.0

An executable reading of https://www.w3.org/TR/1999/REC-xpath-19991116/. Left out are variables, the
namespace axis, and id(), which needs a document type declaration.
-/

namespace Spec.XPath

open Spec.Xml (isSpace isNameStart isNameChar)

/-! ## 5 Data Model -/

inductive Kind where
  | root | element | attr | text | comment | pi
  deriving BEq, Inhabited

/-- Nodes are numbered in document order, so an index is all it takes to identify and sort them. -/
structure Info where
  kind : Kind
  uri : String := ""
  «local» : String := ""
  qname : String := ""
  value : String := ""
  parent : Option Nat := none
  children : List Nat := []
  attributes : List Nat := []
  deriving Inhabited

abbrev Doc := Array Info

partial def build (env : Xml.Bindings) (parent : Nat) (node : Xml.Node) : StateM Doc Nat := do
  let add (info : Info) : StateM Doc Nat := modifyGet fun d => (d.size, d.push { info with parent := some parent })
  match node with
  | .text value | .cdata value => add { kind := .text, value }
  | .comment value => add { kind := .comment, value }
  | .pi target value => add { kind := .pi, «local» := target, qname := target, value }
  | .element tag attrs children =>
    let env := attrs.filterMap Xml.declares ++ env
    let (uri, l) := (Xml.resolve env tag false).getD ("", tag)
    let self ← add { kind := .element, uri, «local» := l, qname := tag }
    let mut own := []
    for (n, value) in attrs.filter fun a => (Xml.declares a).isNone do
      let (uri, l) := (Xml.resolve env n true).getD ("", n)
      own := (← modifyGet fun d => (d.size, d.push { kind := .attr, uri, «local» := l, qname := n, value, parent := some self })) :: own
    let ids ← children.mapM (build env self)
    modify fun d => d.modify self fun i => { i with children := ids, attributes := own.reverse }
    return self

def buildDoc (nodes : List Xml.Node) : Doc :=
  let go : StateM Doc Unit := do
    let ids ← nodes.mapM (build [("xml", Xml.xmlNamespace)] 0)
    modify fun d => d.modify 0 fun i => { i with children := ids }
  (go.run #[{ kind := .root }]).2

def parentOf (d : Doc) (n : Nat) : Option Nat := d[n]!.parent

partial def ancestors (d : Doc) (n : Nat) : List Nat :=
  match parentOf d n with
  | some p => p :: ancestors d p
  | none => []

partial def descendants (d : Doc) (n : Nat) : List Nat :=
  d[n]!.children.flatMap fun c => c :: descendants d c

/-- The string-value of a node -/
def stringValue (d : Doc) (n : Nat) : String :=
  match d[n]!.kind with
  | .root | .element => String.join ((descendants d n).filterMap fun c => if d[c]!.kind == .text then some d[c]!.value else none)
  | _ => d[n]!.value

/-! ## Expressions -/

inductive Axis where
  | child | descendant | parent | ancestor | followingSibling | precedingSibling | following | preceding
  | attr | self | descendantOrSelf | ancestorOrSelf

inductive Test where
  | any | name (uri «local» : String) | anyIn (uri : String) | node | text | comment | pi (target : Option String)

inductive Expr where
  | num (n : Float)
  | str (s : String)
  | call (f : String) (args : List Expr)
  | binary (op : String) (l r : Expr)
  | neg (e : Expr)
  | context
  | root
  | step (from' : Expr) (axis : Axis) (test : Test) (predicates : List Expr)
  | filter (e predicate : Expr)
  deriving Inhabited

/-! ## 3.7 Lexical Structure -/

inductive Token where
  | sym (s : String) | op (s : String) | name (s : String) | func (s : String) | nodeType (s : String)
  | axis (s : String) | lit (s : String) | num (s : String)
  deriving BEq, Repr

def digitsAnd (s : List Char) : List Char × List Char := s.span Char.isDigit

/-- Whether a token in this position ends an operand, so that "*" and names after it are operators -/
def operatorExpected : Option Token → Bool
  | none => false
  | some (.op _) => false
  | some (.sym s) => !(["@", "::", "(", "[", ","].contains s)
  | some _ => true

partial def lex (input : List Char) (acc : List Token := []) : Option (List Token) := do
  let last := acc.head?
  match input with
  | [] => return acc.reverse
  | c :: rest =>
    if isSpace c then lex rest acc
    else if c == '"' || c == '\'' then
      let (value, rest) := rest.span (· != c)
      if rest.isEmpty then none else lex (rest.drop 1) (.lit (String.ofList value) :: acc)
    else if c.isDigit || (c == '.' && ((rest.head?.map Char.isDigit).getD false)) then
      let (whole, rest) := digitsAnd input
      match rest with
      | '.' :: rest =>
        let (fraction, rest) := digitsAnd rest
        lex rest (.num (String.ofList (whole ++ '.' :: fraction)) :: acc)
      | _ => lex rest (.num (String.ofList whole) :: acc)
    else
      let double := String.ofList (input.take 2)
      if ["//", "!=", "<=", ">="].contains double then lex (input.drop 2) (.op double :: acc)
      else if ["..", "::"].contains double then lex (input.drop 2) (.sym double :: acc)
      else if "()[].@,".contains c then lex rest (.sym c.toString :: acc)
      else if "/|+-=<>".contains c then lex rest (.op c.toString :: acc)
      else if c == '*' then lex rest ((if operatorExpected last then .op "*" else .name "*") :: acc)
      else if isNameStart c && c != ':' then
        let ncName (s : List Char) := s.span fun c => isNameChar c && c != ':'
        let (first, rest) := ncName input
        let first := String.ofList first
        if operatorExpected last then
          if ["and", "or", "mod", "div"].contains first then lex rest (.op first :: acc) else none
        else
          -- a QName, or NCName ":" "*"
          let (whole, rest) := match rest with
            | ':' :: '*' :: rest => (first ++ ":*", rest)
            | ':' :: c :: tail =>
              if isNameStart c && c != ':' then
                let (l, rest) := ncName (c :: tail)
                (first ++ ":" ++ String.ofList l, rest)
              else (first, rest)
            | _ => (first, rest)
          match rest.dropWhile isSpace with
          | '(' :: _ =>
            if ["comment", "text", "processing-instruction", "node"].contains whole then lex rest (.nodeType whole :: acc)
            else lex rest (.func whole :: acc)
          | ':' :: ':' :: _ => lex rest (.axis whole :: acc)
          | _ => lex rest (.name whole :: acc)
      else none

/-! ## Grammar -/

abbrev P := StateT (List Token) Option

def next : P Token := do
  match ← get with
  | t :: rest => set rest; return t
  | [] => failure

def accept (t : Token) : P Bool := do
  if (← get).head? == some t then
    modify (·.drop 1)
    return true
  return false

def expect (s : String) : P Unit := do unless ← accept (.sym s) do failure

def number (s : String) : Float :=
  let (whole, fraction) := match s.splitOn "." with
    | [w, f] => (w, f)
    | _ => (s, "")
  Float.ofScientific ((whole ++ fraction).toNat?.getD 0) true fraction.length

def axisNamed : String → Option Axis
  | "child" => some .child | "descendant" => some .descendant | "parent" => some .parent
  | "ancestor" => some .ancestor | "following-sibling" => some .followingSibling
  | "preceding-sibling" => some .precedingSibling | "following" => some .following
  | "preceding" => some .preceding | "attribute" => some .attr | "self" => some .self
  | "descendant-or-self" => some .descendantOrSelf | "ancestor-or-self" => some .ancestorOrSelf
  | _ => none

/-- The prefixes that test expressions may use -/
def prefixes : Xml.Bindings := [("p", "urn:p"), ("q", "urn:q"), ("xml", Xml.xmlNamespace)]

def everything (e : Expr) : Expr := .step e .descendantOrSelf .node []

/-- Binary operators by increasing precedence: [21] to [27] -/
def levels : List (List String) :=
  [["or"], ["and"], ["=", "!="], ["<", "<=", ">", ">="], ["+", "-"], ["*", "div", "mod"]]

mutual

partial def binary : List (List String) → P Expr
  | [] => unary
  | ops :: tighter => do
    let mut left ← binary tighter
    repeat
      match (← get).head? with
      | some (.op o) =>
        if ops.contains o then
          _ ← next
          left := .binary o left (← binary tighter)
        else break
      | _ => break
    return left

/-- [27] UnaryExpr -/
partial def unary : P Expr := do
  if ← accept (.op "-") then return .neg (← unary) else union

/-- [18] UnionExpr -/
partial def union : P Expr := do
  let mut left ← path
  while ← accept (.op "|") do left := .binary "|" left (← path)
  return left

partial def expr : P Expr := binary levels

/-- [19] PathExpr -/
partial def path : P Expr := do
  match (← get).head? with
  | some (.op "/") =>
    _ ← next
    if startsStep (← get).head? then relative .root else return .root
  | some (.op "//") => _ ← next; relative (everything .root)
  | some (.sym "(") | some (.lit _) | some (.num _) | some (.func _) =>
    let mut e ← primary
    while (← get).head? == some (.sym "[") do e := .filter e (← predicate)
    if ← accept (.op "/") then relative e
    else if ← accept (.op "//") then relative (everything e)
    else return e
  | _ => relative .context
where
  startsStep : Option Token → Bool
    | some (.name _) | some (.nodeType _) | some (.axis _) | some (.sym ".") | some (.sym "..") | some (.sym "@") => true
    | _ => false

/-- [3] RelativeLocationPath -/
partial def relative (start : Expr) : P Expr := do
  let e ← step start
  if ← accept (.op "/") then relative e
  else if ← accept (.op "//") then relative (everything e)
  else return e

/-- [4] Step -/
partial def step (start : Expr) : P Expr := do
  if ← accept (.sym ".") then return .step start .self .node []
  if ← accept (.sym "..") then return .step start .parent .node []
  let axis ← do
    if ← accept (.sym "@") then pure .attr
    else match (← get).head? with
      | some (.axis a) => _ ← next; expect "::"; axisNamed a
      | _ => pure .child
  let test ← nodeTest
  let mut predicates := []
  while (← get).head? == some (.sym "[") do predicates := (← predicate) :: predicates
  return .step start axis test predicates.reverse

/-- [7] NodeTest -/
partial def nodeTest : P Test := do
  match ← next with
  | .name "*" => return .any
  | .name n =>
    match n.splitOn ":" with
    | [l] => return .name "" l
    | [p, "*"] => return .anyIn (← prefixes.lookup p)
    | [p, l] => return .name (← prefixes.lookup p) l
    | _ => failure
  | .nodeType t =>
    expect "("
    let target ← match (← get).head? with
      | some (.lit s) => if t == "processing-instruction" then _ ← next; pure (some s) else failure
      | _ => pure none
    expect ")"
    match t with
    | "node" => return .node
    | "text" => return .text
    | "comment" => return .comment
    | _ => return .pi target
  | _ => failure

partial def predicate : P Expr := do
  expect "["
  let e ← expr
  expect "]"
  return e

/-- [15] PrimaryExpr -/
partial def primary : P Expr := do
  match ← next with
  | .sym "(" => let e ← expr; expect ")"; return e
  | .lit s => return .str s
  | .num s => return .num (number s)
  | .func f =>
    expect "("
    if ← accept (.sym ")") then return .call f []
    let mut args := [← expr]
    while ← accept (.sym ",") do args := (← expr) :: args
    expect ")"
    return .call f args.reverse
  | _ => failure

end

def parse (s : String) : Option Expr := do
  let (e, rest) ← expr.run (← lex s.toList)
  if rest.isEmpty then some e else none

/-! ## Values and conversions -/

inductive Value where
  | nodes (ns : List Nat)   -- in document order
  | bool (b : Bool)
  | num (n : Float)
  | str (s : String)

def nan : Float := 0.0 / 0.0

/-- The exact value of a finite number that is not negative -/
def exactly (n : Float) : Rat :=
  let bits : Nat := n.toBits.toNat
  let exponent : Nat := bits / 2 ^ 52 % 2 ^ 11
  let mantissa : Nat := bits % 2 ^ 52
  if exponent == 0 then mkRat mantissa (2 ^ 1074)
  else mkRat ((mantissa + 2 ^ 52) * 2 ^ exponent) (2 ^ 1075)

/-- 4.4 number() of a string -/
def toNumber (s : String) : Float :=
  let s := (s.toList.dropWhile isSpace).reverse.dropWhile isSpace |>.reverse
  let (negative, s) := match s with
    | '-' :: s => (true, s)
    | _ => (false, s)
  let (whole, rest) := digitsAnd s
  let fraction? : Option (List Char) := match rest with
    | [] => some []
    | '.' :: f => if f.all Char.isDigit then some f else none
    | _ => none
  match fraction? with
  | some f => if whole.isEmpty && f.isEmpty then nan else
    let n := number (String.ofList (whole ++ '.' :: f))
    if negative then -n else n
  | none => nan

/-- 4.2 string() of a number: decimal, with no more digits than are needed to tell it from others -/
def numberToString (n : Float) : String := Id.run do
  if n.isNaN then return "NaN"
  if n == 0.0 then return "0"
  if n.isInf then return if n > 0.0 then "Infinity" else "-Infinity"
  let sign := if n < 0.0 then "-" else ""
  let n := n.abs
  if n.floor == n && n < 1e18 then return sign ++ toString n.toUInt64.toNat
  for places in [0:330] do
    -- the closest number with this many decimal places
    let scaled : Rat := exactly n * ((10 ^ places : Nat) : Rat)
    let digits := (scaled + mkRat 1 2).floor.toNat
    if Float.ofScientific digits true places == n then
      let text := toString digits
      if places == 0 then return sign ++ text
      let text := String.ofList (List.replicate (places + 1 - text.length) '0') ++ text
      return sign ++ (text.take (text.length - places)).toString ++ "." ++ (text.drop (text.length - places)).toString
  return "?"

def toStr (d : Doc) : Value → String
  | .nodes [] => ""
  | .nodes (n :: _) => stringValue d n
  | .bool b => if b then "true" else "false"
  | .num n => numberToString n
  | .str s => s

def toNum (d : Doc) : Value → Float
  | .num n => n
  | .bool b => if b then 1.0 else 0.0
  | v => toNumber (toStr d v)

def toBool : Value → Bool
  | .nodes ns => !ns.isEmpty
  | .bool b => b
  | .num n => !(n == 0.0 || n.isNaN)
  | .str s => s != ""

/-! ## 2 Location Paths -/

/-- Nodes on an axis, nearest first, which is the order that position() counts in -/
def onAxis (d : Doc) (n : Nat) : Axis → List Nat
  | .child => d[n]!.children
  | .descendant => descendants d n
  | .parent => (parentOf d n).toList
  | .ancestor => ancestors d n
  | .followingSibling => if d[n]!.kind == .attr then [] else (siblings n).filter (· > n)
  | .precedingSibling => if d[n]!.kind == .attr then [] else ((siblings n).filter (· < n)).reverse
  | .following => (all.filter fun m => m > n && !(descendants d n).contains m)
  | .preceding => (all.filter fun m => m < n && !(ancestors d n).contains m).reverse
  | .attr => d[n]!.attributes
  | .self => [n]
  | .descendantOrSelf => n :: descendants d n
  | .ancestorOrSelf => n :: ancestors d n
where
  siblings (n : Nat) : List Nat := ((parentOf d n).map fun p => d[p]!.children).getD []
  all : List Nat := (List.range d.size).filter fun m => d[m]!.kind != .attr

def passes (d : Doc) (axis : Axis) (test : Test) (n : Nat) : Bool :=
  let i := d[n]!
  let principal := match axis with
    | .attr => i.kind == .attr
    | _ => i.kind == .element
  match test with
  | .any => principal
  | .name uri l => principal && i.uri == uri && i.local == l
  | .anyIn uri => principal && i.uri == uri
  | .node => true
  | .text => i.kind == .text
  | .comment => i.kind == .comment
  | .pi target => i.kind == .pi && (target.map (· == i.local)).getD true

def inOrder (ns : List Nat) : List Nat := (ns.mergeSort (· ≤ ·)).eraseDups

/-! ## 3.4 Booleans -/

def compareAtoms (op : String) (l r : Value) (d : Doc) : Bool :=
  if op == "=" || op == "!=" then
    let equal := match l, r with
      | .bool _, _ | _, .bool _ => toBool l == toBool r
      | .num _, _ | _, .num _ => toNum d l == toNum d r
      | _, _ => toStr d l == toStr d r
    if op == "=" then equal else !equal
  else
    let (l, r) := (toNum d l, toNum d r)
    match op with
    | "<" => l < r
    | "<=" => l ≤ r
    | ">" => l > r
    | _ => l ≥ r

def compareValues (op : String) (l r : Value) (d : Doc) : Bool :=
  let strings (ns : List Nat) : List Value := ns.map fun n => .str (stringValue d n)
  match l, r with
  | .nodes a, .nodes b => (strings a).any fun x => (strings b).any fun y => compareAtoms op x y d
  | .nodes _, .bool _ | .bool _, .nodes _ => compareAtoms op (.bool (toBool l)) (.bool (toBool r)) d
  | .nodes a, _ => (strings a).any fun x => compareAtoms op x r d
  | _, .nodes b => (strings b).any fun y => compareAtoms op l y d
  | _, _ => compareAtoms op l r d

/-! ## 3.5 Numbers and 4.4 Number Functions -/

/-- The remainder from a truncating division -/
def fmod (a b : Float) : Float :=
  if a.isNaN || b.isNaN || a.isInf || b == 0.0 then nan
  else if b.isInf then a
  else
    let (x, y) := (exactly a.abs, exactly b.abs)
    let r : Rat := x - y * ((x / y).floor : Rat)
    let r := Float.ofInt r.num / Float.ofNat r.den
    if a < 0.0 then -r else r

/-- The closest integer, the one closer to positive infinity if there are two -/
def round (n : Float) : Float :=
  if n.isNaN || n.isInf || n.floor == n then n
  else if n < 0.0 && n ≥ -0.5 then -0.0
  else if n - n.floor < 0.5 then n.floor else n.ceil

/-! ## 4.2 String Functions -/

def normalizeSpace (s : String) : String :=
  " ".intercalate ((s.split isSpace).toList.map (·.toString) |>.filter (· != ""))

/-- The characters whose position p satisfies p ≥ round(start) and p < round(start) + round(length) -/
def substring (s : String) (start : Float) (length : Option Float) : String :=
  let first := round start
  String.ofList <| (s.toList.zipIdx 1).filterMap fun (c, i) =>
    let p := Float.ofNat i
    if p ≥ first && (length.map fun l => decide (p < first + round l)).getD true then some c else none

def translate (s from' to : String) : String :=
  String.ofList <| s.toList.filterMap fun c =>
    match from'.toList.idxOf? c with
    | none => some c
    | some i => to.toList[i]?

def before (s t : String) : String := if t == "" then "" else
  match s.splitOn t with
  | first :: _ :: _ => first
  | _ => ""

def after (s t : String) : String := if t == "" then s else
  match s.splitOn t with
  | _ :: rest@(_ :: _) => t.intercalate rest
  | _ => ""

def contains (s t : String) : Bool := t == "" || (s.splitOn t).length > 1

partial def language (d : Doc) (n : Nat) : Option String :=
  match d[n]!.attributes.find? fun a => d[a]!.uri == Xml.xmlNamespace && d[a]!.local == "lang" with
  | some a => some d[a]!.value
  | none => (parentOf d n).bind (language d)

/-! ## Evaluation -/

/-- The recommendation leaves it to the host language what the position and size are outside of all
predicates. libxml2 does not define them there, so position() and last() are errors: `none`. -/
structure Context where
  node : Nat
  position : Option Nat
  size : Option Nat

def call (d : Doc) (ctx : Context) : String → List Value → Option Value
  | "last", [] => ctx.size.map (.num <| .ofNat ·)
  | "position", [] => ctx.position.map (.num <| .ofNat ·)
  | "count", [.nodes ns] => some (.num (.ofNat ns.length))
  | "sum", [.nodes ns] => some (.num (ns.foldl (fun t n => t + toNumber (stringValue d n)) 0.0))
  | "local-name", args => named args (·.local)
  | "namespace-uri", args => named args (·.uri)
  | "name", args => named args (·.qname)
  | "string", [] => some (.str (stringValue d ctx.node))
  | "string", [v] => some (.str (toStr d v))
  | "concat", vs => if vs.length < 2 then none else some (.str (String.join (vs.map (toStr d))))
  | "starts-with", [a, b] => some (.bool ((toStr d a).startsWith (toStr d b)))
  | "contains", [a, b] => some (.bool (contains (toStr d a) (toStr d b)))
  | "substring-before", [a, b] => some (.str (before (toStr d a) (toStr d b)))
  | "substring-after", [a, b] => some (.str (after (toStr d a) (toStr d b)))
  | "substring", [a, b] => some (.str (substring (toStr d a) (toNum d b) none))
  | "substring", [a, b, c] => some (.str (substring (toStr d a) (toNum d b) (some (toNum d c))))
  | "string-length", [] => some (.num (.ofNat (stringValue d ctx.node).length))
  | "string-length", [v] => some (.num (.ofNat (toStr d v).length))
  | "normalize-space", [] => some (.str (normalizeSpace (stringValue d ctx.node)))
  | "normalize-space", [v] => some (.str (normalizeSpace (toStr d v)))
  | "translate", [a, b, c] => some (.str (translate (toStr d a) (toStr d b) (toStr d c)))
  | "boolean", [v] => some (.bool (toBool v))
  | "not", [v] => some (.bool (!toBool v))
  | "true", [] => some (.bool true)
  | "false", [] => some (.bool false)
  | "lang", [v] =>
    let wanted := (toStr d v).toLower
    some (.bool (((language d ctx.node).map fun l =>
      l.toLower == wanted || l.toLower.startsWith (wanted ++ "-")).getD false))
  | "number", [] => some (.num (toNumber (stringValue d ctx.node)))
  | "number", [v] => some (.num (toNum d v))
  | "floor", [v] => some (.num (toNum d v).floor)
  | "ceiling", [v] => some (.num (toNum d v).ceil)
  | "round", [v] => some (.num (round (toNum d v)))
  | _, _ => none
where
  named (args : List Value) (part : Info → String) : Option Value :=
    match args with
    | [] => some (.str (part d[ctx.node]!))
    | [.nodes []] => some (.str "")
    | [.nodes (n :: _)] => some (.str (part d[n]!))
    | _ => none

mutual

partial def eval (d : Doc) (ctx : Context) : Expr → Option Value
  | .num n => some (.num n)
  | .str s => some (.str s)
  | .context => some (.nodes [ctx.node])
  | .root => some (.nodes [0])
  | .neg e => return .num (-(toNum d (← eval d ctx e)))
  | .call f args => do call d ctx f (← args.mapM (eval d ctx))
  | .binary "or" l r => do
    if toBool (← eval d ctx l) then return .bool true
    return .bool (toBool (← eval d ctx r))
  | .binary "and" l r => do
    unless toBool (← eval d ctx l) do return .bool false
    return .bool (toBool (← eval d ctx r))
  | .binary op l r => do
    let l ← eval d ctx l
    let r ← eval d ctx r
    if ["=", "!=", "<", "<=", ">", ">="].contains op then return .bool (compareValues op l r d)
    if op == "|" then
      match l, r with
      | .nodes a, .nodes b => return .nodes (inOrder (a ++ b))
      | _, _ => none
    let (a, b) := (toNum d l, toNum d r)
    match op with
    | "+" => return .num (a + b)
    | "-" => return .num (a - b)
    | "*" => return .num (a * b)
    | "div" => return .num (a / b)
    | "mod" => return .num (fmod a b)
    | _ => none
  | .step start axis test predicates => do
    let .nodes origins ← eval d ctx start | none
    let found ← origins.mapM fun n =>
      predicates.foldlM (keep d) ((onAxis d n axis).filter (passes d axis test))
    return .nodes (inOrder found.flatten)
  | .filter e p => do
    let .nodes ns ← eval d ctx e | none
    return .nodes (← keep d ns p)

/-- 2.4 Predicates -/
partial def keep (d : Doc) (ns : List Nat) (p : Expr) : Option (List Nat) :=
  (ns.zipIdx 1).filterMapM fun (n, i) => do
    let v ← eval d { node := n, position := i, size := ns.length } p
    let holds := match v with
      | .num x => x == Float.ofNat i
      | v => toBool v
    return if holds then some n else none

end

def Value.render : Value → String
  | .nodes ns => "nodes " ++ " ".intercalate (ns.map toString)
  | .bool b => s!"boolean {b}"
  | .num n => "number " ++ numberToString n
  | .str s => "string " ++ s

def run (d : Doc) (node : Nat) (expression : String) : String :=
  match parse expression >>= eval d { node, position := none, size := none } with
  | some v => v.render
  | none => "error"

end Spec.XPath
