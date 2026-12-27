/-! In-place mutation of a uniquely owned `ByteArray`, in tight loops. -/

partial def strike (a : ByteArray) (i step n : Nat) : ByteArray :=
  if i ≤ n then strike (a.set! i 0) (i + step) step n else a

partial def sieve (a : ByteArray) (p n : Nat) : ByteArray :=
  if p * p > n then a
  else sieve (if a.get! p == 1 then strike a (p * p) p n else a) (p + 1) n

partial def count (a : ByteArray) (i n acc : Nat) : Nat :=
  if i > n then acc else count a (i + 1) n (acc + (a.get! i).toNat)

def main (args : List String) : IO Unit := do
  let n := (args.head?.bind String.toNat?).getD 100
  let a := ByteArray.mk (Array.replicate (n + 1) 1)
  IO.println s!"primes up to {n}: {count (sieve a 2 n) 2 n 0}"
