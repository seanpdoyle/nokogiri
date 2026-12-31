/-!
# Escaping character data

`escapeText` and `escapeAttr` say what the serializer has to write for text and for attribute
values. The theorems below are what makes them correct:

* a processor reads back exactly the string that was written (`unescape_escapeText`,
  `unescape_escapeAttr`), and
* nothing in the output can be mistaken for markup, or altered by the normalization of line ends
  (XML 1.0, 2.11) and attribute values (3.3.3) that happens before references are replaced.

`Nokogiri::Pure::Escape` does not work through a string character by character. It replaces one
special character after the other, because that is faster. `replaceInTurn_eq` proves that this gives
the same result, and it is only true in the right order: "&" has to come first.
-/

namespace Spec.Escape

def escapeTextChar : Char → List Char
  | '&' => "&amp;".toList
  | '<' => "&lt;".toList
  | '>' => "&gt;".toList
  | '\r' => "&#13;".toList
  | c => [c]

def escapeText (s : List Char) : List Char := s.flatMap escapeTextChar

def escapeAttrChar : Char → List Char
  | '&' => "&amp;".toList
  | '<' => "&lt;".toList
  | '>' => "&gt;".toList
  | '"' => "&quot;".toList
  | '\r' => "&#13;".toList
  | '\n' => "&#10;".toList
  | '\t' => "&#9;".toList
  | c => [c]

def escapeAttr (s : List Char) : List Char := s.flatMap escapeAttrChar

/-- Replaces the references that the two functions above produce. -/
def unescape : List Char → List Char
  | '&' :: 'a' :: 'm' :: 'p' :: ';' :: s => '&' :: unescape s
  | '&' :: 'l' :: 't' :: ';' :: s => '<' :: unescape s
  | '&' :: 'g' :: 't' :: ';' :: s => '>' :: unescape s
  | '&' :: 'q' :: 'u' :: 'o' :: 't' :: ';' :: s => '"' :: unescape s
  | '&' :: '#' :: '1' :: '3' :: ';' :: s => '\r' :: unescape s
  | '&' :: '#' :: '1' :: '0' :: ';' :: s => '\n' :: unescape s
  | '&' :: '#' :: '9' :: ';' :: s => '\t' :: unescape s
  | c :: s => c :: unescape s
  | [] => []

theorem unescape_cons (c : Char) (s : List Char) (h : c ≠ '&') :
    unescape (c :: s) = c :: unescape s := by
  rw [unescape.eq_def]
  split <;> rename_i heq <;> cases heq <;> first | exact absurd rfl h | rfl

theorem unescape_escapeTextChar (c : Char) (s : List Char) :
    unescape (escapeTextChar c ++ s) = c :: unescape s := by
  unfold escapeTextChar
  split <;> simp_all [unescape, unescape_cons]

theorem unescape_escapeText (s : List Char) : unescape (escapeText s) = s := by
  induction s with
  | nil => rfl
  | cons c s ih =>
    rw [escapeText, List.flatMap_cons, unescape_escapeTextChar]
    exact congrArg _ ih

theorem unescape_escapeAttrChar (c : Char) (s : List Char) :
    unescape (escapeAttrChar c ++ s) = c :: unescape s := by
  unfold escapeAttrChar
  split <;> simp_all [unescape, unescape_cons]

theorem unescape_escapeAttr (s : List Char) : unescape (escapeAttr s) = s := by
  induction s with
  | nil => rfl
  | cons c s ih =>
    rw [escapeAttr, List.flatMap_cons, unescape_escapeAttrChar]
    exact congrArg _ ih

/-- Escaped text contains no "<", so it cannot start markup, no ">", so it cannot contain the
"]]>" that 2.4 forbids, and no carriage return, so line end normalization leaves it alone. -/
theorem escapeText_safe (s : List Char) :
    ∀ c ∈ escapeText s, c ≠ '<' ∧ c ≠ '>' ∧ c ≠ '\r' := by
  intro c hc
  simp only [escapeText, List.mem_flatMap] at hc
  obtain ⟨d, _, hd⟩ := hc
  unfold escapeTextChar at hd
  split at hd <;> simp at hd <;> grind

/-- An escaped attribute value contains neither the quote around it nor any white space that
attribute value normalization would turn into spaces. -/
theorem escapeAttr_safe (s : List Char) :
    ∀ c ∈ escapeAttr s, c ≠ '<' ∧ c ≠ '"' ∧ c ≠ '\r' ∧ c ≠ '\n' ∧ c ≠ '\t' := by
  intro c hc
  simp only [escapeAttr, List.mem_flatMap] at hc
  obtain ⟨d, _, hd⟩ := hc
  unfold escapeAttrChar at hd
  split at hd <;> simp at hd <;> grind

/-- `str.split(c, -1).join(by)` -/
def replace (c : Char) (by' : List Char) (s : List Char) : List Char :=
  s.flatMap fun d => if d = c then by' else [d]

/-- What `Nokogiri::Pure::Escape.xml_text` does. -/
def replaceInTurn (s : List Char) : List Char :=
  replace '\r' "&#13;".toList <| replace '>' "&gt;".toList <| replace '<' "&lt;".toList <|
    replace '&' "&amp;".toList s

theorem replace_append (c : Char) (r a b : List Char) :
    replace c r (a ++ b) = replace c r a ++ replace c r b := by
  simp [replace]

theorem replaceInTurn_eq (s : List Char) : replaceInTurn s = escapeText s := by
  induction s with
  | nil => rfl
  | cons c s ih =>
    have step : replaceInTurn (c :: s) = replaceInTurn [c] ++ replaceInTurn s := by
      have : c :: s = [c] ++ s := rfl
      simp only [replaceInTurn, this, replace_append]
    rw [step, ih]
    simp only [escapeText, List.flatMap_cons]
    congr 1
    unfold escapeTextChar
    split <;> first | decide | simp_all [replaceInTurn, replace]

end Spec.Escape
