import Zstd

/-- File-to-file decoder driver for testing the specification.
Usage: `ZstdDecoder input.zst output.bin [dictFile] [--loose]`
`--loose` selects the loosest config (optimized-decoder behavior);
default is the strictest config. -/
def main (args : List String) : IO Unit := do
  let args := args.filter (· != "--")
  let loose := args.contains "--loose"
  let files := args.filter (fun a => !a.startsWith "--")
  match files with
  | input :: output :: rest =>
    let dict ← match rest.head? with
      | some dictFile =>
        let bytes ← IO.FS.readBinFile dictFile
        match Zstd.Dictionary.parseDictionary
            (if loose then Zstd.loosestConfig else Zstd.strictestConfig)
            bytes with
        | .ok d => pure d
        | .error e => throw (IO.userError s!"dictionary: {repr e}")
      | none => pure Zstd.Dictionary.empty
    let cfg := if loose then Zstd.loosestConfig else Zstd.strictestConfig
    let inputBytes ← IO.FS.readBinFile input
    match Zstd.decode cfg inputBytes dict with
    | .ok out => IO.FS.writeBinFile output ⟨out⟩
    | .error e => throw (IO.userError s!"decode: {repr e}")
  | _ =>
    throw (IO.userError "usage: ZstdDecoder input.zst output.bin [dictFile] [--loose]")
