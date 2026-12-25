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
    let cfg := if loose then Zstd.loosestConfig else Zstd.strictestConfig
    -- Keep the dictionary as bytes. The decoder resolves it only
    -- when a frame needs it, so empty input and skippable frames
    -- do not reject a dictionary that no frame uses.
    let dict : Zstd.DecodeDictionary ← match rest.head? with
      | some dictFile => pure (.bytes (← IO.FS.readBinFile dictFile))
      | none => pure (.parsed Zstd.Dictionary.empty)
    let inputBytes ← IO.FS.readBinFile input
    match Zstd.decode cfg inputBytes dict with
    | .ok out => IO.FS.writeBinFile output ⟨out⟩
    | .error e => throw (IO.userError s!"decode: {repr e}")
  | _ =>
    throw (IO.userError "usage: ZstdDecoder input.zst output.bin [dictFile] [--loose]")
