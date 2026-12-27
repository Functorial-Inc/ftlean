/-! Allocation, reference counting and pattern matching. -/

inductive Tree where
  | leaf
  | node (l r : Tree)

def Tree.make : Nat → Tree
  | 0 => .node .leaf .leaf
  | d + 1 => .node (make d) (make d)

def Tree.check : Tree → Nat
  | .leaf => 0
  | .node l r => 1 + l.check + r.check

def main (args : List String) : IO Unit := do
  let maxDepth := (args.head?.bind String.toNat?).getD 6
  let long := Tree.make maxDepth
  let mut d := 4
  while d ≤ maxDepth do
    let iters := 2 ^ (maxDepth - d + 4)
    let mut total := 0
    for i in [0:iters] do
      total := total + (Tree.make (d + i % 2)).check
    IO.println s!"{iters} trees of depth {d}, check {total}"
    d := d + 4
  IO.println s!"long lived tree, check {long.check}"
