/-! Function calls and small-`Nat` arithmetic (tagged-pointer fast paths). -/

def fib : Nat → Nat
  | 0 => 0
  | 1 => 1
  | n + 2 => fib (n + 1) + fib n

def main (args : List String) : IO Unit := do
  let n := (args.head?.bind String.toNat?).getD 10
  IO.println s!"fib {n} = {fib n}"
