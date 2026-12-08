= Typeset

Typst is a document creation language.

Typeset is a macOS application that compiles and displays Typst files. It is free and open source.

#columns(2)[

== Math

Using mostly-familiar markup language:

#set math.equation(numbering: "(1)")

$ sum_(k=0)^n k
    &= 1 + ... + n \
    &= (n(n+1)) / 2 $ <reference>

It's easy to point back to @reference using \@ references.

== Units

#import "@preview/unify:0.8.1": num,qty,numrange,qtyrange

$ δ B = qty("14+2-5", "fT/Hz^0.5") $

== Diagrams

#import "@preview/fletcher:0.5.8" as fletcher: diagram, node, edge
#import fletcher.shapes: diamond

#diagram(
    node-stroke: 1pt,
    node((0,0), [Should I stand \ near this thing?],
            corner-radius: 2pt, extrude: (0, 3)),
    edge("-|>"),
    node((0,1), [Are \ physicists excited \ about it?],
            shape: diamond),
    edge("-|>", [No]),
    edge("d","-|>", [Yes]),
    node((1,1), [Maybe]),
    node((0,2), [No]),
)

from https://xkcd.com/2662/

== Finite automata

#{
    import "@preview/finite:0.5.1": automaton
    automaton(
  (
    q0:       (q1: 0, q0: "0,1"),
    q1:       (q0: (0, 1), q2: "0"),
    q2:       none,
  ),
  initial: "q1",
  final: ("q0",),
)
}

== Chemistry

#import "@preview/typed-smiles:0.4.0": smiles, ce, rxn-arrow, mol, reaction

#{
reaction(
      mol(smiles("C1=CC=CC=C1"), label: [benzene]),
      rxn-arrow(above: ce("Br2"), below: ce("FeBr3")),
      mol(smiles("BrC1=CC=CC=C1"), label: [bromobenzene])
)
}

== Quantum circuits

#{
  import "@preview/quill:0.7.2": *
  quantum-circuit(
    lstick($|0〉$), $H$, ctrl(1), rstick($(|00〉+|11〉)/√2$, n: 2), [\ ],
    lstick($|0〉$), 1, targ(), 1
  )
}

== Timelines

#import "@preview/timeliney:0.4.0"

#timeliney.timeline(
show-grid: true,
{
   import timeliney: *
    headerline(group(([Year 1], 4)), group(([Year 2], 2)))

   headerline(
      group(..range(4).map(n => strong("Q" + str(n + 1)))),
      group(..range(2).map(n => strong("Q" + str(n + 1)))),
    )

    taskgroup(
        title: [*Research*],
      {
        task("Research", (from:0, to: 2))
        task("Develop", (from:2, to: 4))
        task("Report", (from:4, to: 6))
      }
   )

    milestone(at: 5.75, [Test])
}
)

== Graphs

#import "@preview/lilaq:0.6.0" as lq

#let xs = lq.linspace(0, 3, num: 80)
#lq.diagram(
  title: [Distribution],
  xlabel: $x$,
  ylabel: $y$,
lq.plot(
    xs,
    xs.map(x => x*x*calc.exp(-x*x*1.3)),),
)

]

== Packages

Typeset can save a package that contains multiple `.typ` files, images, fonts, and other compilation assets. Try dragging assets into the sidebar or the text. A font file (`.ttf`, `.otf`, `.ttc`, or `.otc`) added anywhere in the package becomes available to `#set text(font: ...)` automatically. You can "Open Package Contents" in the Finder or remove the .typeset extension to reveal the source files.