/-! Floating point: dense matrix multiplication over `FloatArray`. -/

partial def fill (a : FloatArray) (i n seed : Nat) : FloatArray :=
  if i < n then fill (a.push ((i * seed % 17).toFloat / 17.0)) (i + 1) n seed else a

partial def dot (a b : FloatArray) (n i j k : Nat) (acc : Float) : Float :=
  if k < n then dot a b n i j (k + 1) (acc + a.get! (i * n + k) * b.get! (k * n + j)) else acc

partial def mul (a b c : FloatArray) (n i j : Nat) : FloatArray :=
  if i ≥ n then c
  else if j ≥ n then mul a b c n (i + 1) 0
  else mul a b (c.push (dot a b n i j 0 0.0)) n i (j + 1)

def main (args : List String) : IO Unit := do
  let n := (args.head?.bind String.toNat?).getD 10
  let a := fill (.emptyWithCapacity (n * n)) 0 (n * n) 7
  let b := fill (.emptyWithCapacity (n * n)) 0 (n * n) 11
  let c := mul a b (.emptyWithCapacity (n * n)) n 0 0
  let trace := (List.range n).foldl (fun s i => s + c.get! (i * n + i)) 0.0
  IO.println s!"trace of {n}x{n} product: {trace}"
