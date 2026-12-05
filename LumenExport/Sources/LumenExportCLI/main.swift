import Foundation

let usage = """
usage:
  lumenexport still --scene <file> --out <file> [--assets <folder> --width N --height N --scale N --time S
                    --format png8|png16|tiff16|tiff16f|exrHalf|heif10|jpeg --color displayP3|sRGB|linearDisplayP3
                    --alpha --supersample 1|2|4 --tone clamp|neutral|none|aces --hide id,id]
  lumenexport video --scene <file> --out <file.mov|.mp4> [--assets <folder> --width N --height N --fps F
                    --loop | --start S --end S] [--codec prores422Proxy|prores422LT|prores422|prores422HQ|prores4444|
                    prores4444XQ|hevc10|hevcAlpha|h264 --color sdrP3|sdrRec709|hlg|pq --bitrate N --alpha
                    --supersample 1|2|4 --tone clamp|neutral|none|aces --hide id,id --in-flight N | --preset youtube-live
                    --audio <file> --audio-in S|hh:mm:ss --audio-out S|hh:mm:ss --range loop|audio
                    --set <nodeID>.<prop>=<json or text> (repeatable)]
  lumenexport analyze --audio <file> [--audio-in S|hh:mm:ss --audio-out S|hh:mm:ss]   (audio spectrum analysis timing)
  lumenexport verify --file <file.mov> --frames N [--fps F --width N --height N]   (container and loop-seam checks)
  lumenexport plan  --scene <file> [--assets <folder> --fps F]                       (loop length and seamlessness)
Output: one JSON event per line. Exit codes: 0 success, 1 options or scene, 2 render or a failed verify,
3 encode or cancelled, 4 not a loop.
"""

let args = Arguments(CommandLine.arguments)
switch args.command {
case "still": await still(args)
case "video": await video(args)
case "verify": await verify(args)
case "plan": await plan(args)
case "analyze": await analyze(args)
default:
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(1)
}
