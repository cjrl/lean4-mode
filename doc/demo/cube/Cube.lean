import ProofWidgets.Component.HtmlDisplay

open Lean ProofWidgets
open scoped ProofWidgets.Jsx

/-! The Rubik's cube from ProofWidgets' demos,
a user widget in the infoview. -/

structure RubiksProps where
  seq : Array String := #[]
  deriving ToJson, FromJson, Inhabited

@[widget_module]
def Rubiks : Component RubiksProps where
  javascript :=
    include_str ".lake/packages/proofwidgets/.lake/build/js/rubiks.js"

def scramble := #["L", "L", "D⁻¹", "U⁻¹", "L", "D",
  "D", "L", "U⁻¹", "R", "D", "F", "F", "D"]

#html <Rubiks seq={scramble} />
