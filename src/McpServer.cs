using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;
namespace AITranscriberInstaller {
 // `AITranscriber.exe --mcp`: an MCP server over stdio (newline-delimited JSON-RPC 2.0)
 // that reads the current live session; get_audio_clip saves a WAV into its folder. Stateless: every request works without initialize. Never shows UI;
 // stdout carries JSON-RPC only, diagnostics go to stderr.
 public static class McpServer {
  public const string ServerName = "ai-transcriber", ServerVersion = "1.3.0", LatestProtocol = "2026-07-28";
  static readonly string[] Protocols = { "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28" };

  // Entry point for --mcp (called from Program.Main before any WinForms setup).
  public static int Stdio() {
   try {
    string pointer = Environment.GetEnvironmentVariable("ATS_MCP_POINTER");   // tests only
    if (string.IsNullOrEmpty(pointer)) pointer = LiveSession.DefaultPointerPath();
    var utf8 = new UTF8Encoding(false);
    using (var input = new StreamReader(Console.OpenStandardInput(), utf8, true))
    using (var output = new StreamWriter(Console.OpenStandardOutput(), utf8)) {
     output.NewLine = "\n";
     Run(input, output, pointer);
    }
    return 0;
   } catch (Exception e) { Log("fatal: " + e); return 1; }
  }

  public static void Run(TextReader input, TextWriter output, string pointerPath) {
   string line;
   while ((line = input.ReadLine()) != null) {
    if (line.Trim().Length == 0) continue;
    string reply;
    try { reply = Handle(line, pointerPath); }
    catch (Exception e) { Log("request failed: " + e); reply = Error(null, -32603, "Internal error"); }
    if (reply == null) continue;
    output.Write(reply);
    output.Write('\n');
    output.Flush();
   }
  }

  public static string Handle(string requestLine, string pointerPath) {
   object parsed;
   try { parsed = Serializer().DeserializeObject(requestLine); }
   catch (Exception e) { if (e is ArgumentException || e is InvalidOperationException) return Error(null, -32700, "Parse error"); throw; }
   var req = parsed as Dictionary<string, object>;
   if (req == null) return Error(null, -32600, "Invalid Request");
   bool hasId = req.ContainsKey("id");
   object id = hasId ? req["id"] : null;
   string method = Get(req, "method") as string;
   if (method == null) {
    // A response from the client (we never send requests) or junk without an id.
    if (!hasId || req.ContainsKey("result") || req.ContainsKey("error")) return null;
    return Error(id, -32600, "Invalid Request");
   }
   if (!hasId) return null;   // notifications (notifications/initialized, cancelled, ...) get no reply
   var prms = Get(req, "params") as Dictionary<string, object> ?? new Dictionary<string, object>();
   try {
    switch (method) {
     case "initialize": return Result(id, Initialize(prms));
     case "ping": return Result(id, new Dictionary<string, object>());
     case "tools/list": return Result(id, new Dictionary<string, object> { { "tools", Tools() } });
     case "tools/call": {
      string name = Get(prms, "name") as string;
      var args = Get(prms, "arguments") as Dictionary<string, object> ?? new Dictionary<string, object>();
      if (!IsTool(name)) return Error(id, -32602, "Unknown tool: " + (name ?? "(none)"));
      return Result(id, CallTool(name, args, pointerPath));
     }
     default: return Error(id, -32601, "Method not found: " + method);
    }
   } catch (Exception e) {
    Log(method + " failed: " + e);
    return Error(id, -32603, "Internal error: " + e.Message);
   }
  }

  static Dictionary<string, object> Initialize(Dictionary<string, object> prms) {
   string requested = Get(prms, "protocolVersion") as string;
   string version = Array.IndexOf(Protocols, requested) >= 0 ? requested : LatestProtocol;
   return new Dictionary<string, object> {
    { "protocolVersion", version },
    { "capabilities", new Dictionary<string, object> { { "tools", new Dictionary<string, object> { { "listChanged", false } } } } },
    { "serverInfo", new Dictionary<string, object> { { "name", ServerName }, { "version", ServerVersion } } }
   };
  }

  static readonly string[] ToolNames = { "get_live_transcript", "get_session_info", "get_latest_snapshot", "get_audio_clip" };
  static bool IsTool(string name) { return name != null && Array.IndexOf(ToolNames, name) >= 0; }

  static object[] Tools() {
   return new object[] {
    Tool("get_live_transcript",
     "Live transcript of the meeting being recorded in AI Transcriber Studio on this PC (or the most recent recording), as markdown with [HH:mm:ss] lines. Includes the ongoing, not yet final line. Text is live ASR (often Taglish) and may contain errors. Omit last_minutes or pass 0 for the whole session.",
     new Dictionary<string, object> { { "last_minutes", new Dictionary<string, object> { { "type", "integer" }, { "minimum", 0 }, { "description", "Only the last N minutes; 0 or omitted = whole session." } } } }, null),
    Tool("get_session_info",
     "Status of the current or most recent recording session (status.json): start time, recording/finished, language, model, live delay, ongoing text, file paths.",
     new Dictionary<string, object>(), null),
    Tool("get_latest_snapshot",
     "The latest screenshot (JPEG) of the shared screen or meeting window taken during the recording, if snapshots are on.",
     new Dictionary<string, object>(), null),
    Tool("get_audio_clip",
     "Writes the last N minutes of the recording's audio to a 16 kHz mono WAV in the session folder and returns its path and duration.",
     new Dictionary<string, object> { { "last_minutes", new Dictionary<string, object> { { "type", "integer" }, { "minimum", 1 }, { "description", "Length of the clip in minutes, counted back from the end of the audio recorded so far." } } } },
     new object[] { "last_minutes" })
   };
  }

  static Dictionary<string, object> Tool(string name, string description, Dictionary<string, object> properties, object[] required) {
   var schema = new Dictionary<string, object> { { "type", "object" }, { "properties", properties } };
   if (required != null) schema["required"] = required;
   return new Dictionary<string, object> { { "name", name }, { "description", description }, { "inputSchema", schema } };
  }

  static Dictionary<string, object> CallTool(string name, Dictionary<string, object> args, string pointerPath) {
   int minutes = 0;
   if (name == "get_live_transcript" && !TryMinutes(args, 0, false, out minutes)) return ToolText("last_minutes must be an integer >= 0.", true);
   if (name == "get_audio_clip" && !TryMinutes(args, 1, true, out minutes)) return ToolText("last_minutes must be an integer >= 1.", true);
   string dir = LiveSession.ResolveSessionDir(pointerPath);
   if (dir == null) return ToolText(LiveSession.NoSession, false);
   try {
    switch (name) {
     case "get_live_transcript": return ToolText(LiveSession.FormatForAi(dir, minutes, DateTime.Now), false);
     case "get_session_info": return ToolText(LiveSession.ReadStatusText(dir), false);
     case "get_latest_snapshot": {
      string snap = LiveSession.LatestSnapshot(dir);
      if (snap == null) return ToolText("Wala pang snapshot", false);
      var image = new Dictionary<string, object> { { "type", "image" }, { "data", Convert.ToBase64String(LiveSession.ReadShared(snap)) }, { "mimeType", "image/jpeg" } };
      return new Dictionary<string, object> { { "content", new object[] { image } }, { "isError", false } };
     }
     default: {
      string clip = LiveSession.WriteAudioClip(dir, minutes);
      double seconds = Math.Max(0L, new FileInfo(clip).Length - 44) / 32000.0;
      return ToolText("Audio clip (16 kHz mono WAV, " + seconds.ToString("0.0", CultureInfo.InvariantCulture) + " s): " + clip, false);
     }
    }
   } catch (Exception e) {
    Log(name + " failed: " + e);
    return ToolText(name + " failed: " + e.Message, true);
   }
  }

  static bool TryMinutes(Dictionary<string, object> args, int min, bool required, out int minutes) {
   minutes = 0;
   object v = Get(args, "last_minutes");
   if (v == null) return !required;
   decimal d;
   if (v is int || v is long || v is decimal || v is double) d = Convert.ToDecimal(v, CultureInfo.InvariantCulture);
   else if (!(v is string) || !decimal.TryParse((string)v, NumberStyles.Integer, CultureInfo.InvariantCulture, out d)) return false;
   if (d != decimal.Truncate(d) || d < min || d > int.MaxValue) return false;
   minutes = (int)d;
   return true;
  }

  static Dictionary<string, object> ToolText(string text, bool isError) {
   var item = new Dictionary<string, object> { { "type", "text" }, { "text", text } };
   return new Dictionary<string, object> { { "content", new object[] { item } }, { "isError", isError } };
  }

  static string Result(object id, object result) {
   return Serializer().Serialize(new Dictionary<string, object> { { "jsonrpc", "2.0" }, { "id", id }, { "result", result } });
  }

  static string Error(object id, int code, string message) {
   return Serializer().Serialize(new Dictionary<string, object> { { "jsonrpc", "2.0" }, { "id", id }, { "error", new Dictionary<string, object> { { "code", code }, { "message", message } } } });
  }

  static JavaScriptSerializer Serializer() { return new JavaScriptSerializer { MaxJsonLength = int.MaxValue, RecursionLimit = 64 }; }
  static object Get(Dictionary<string, object> d, string key) { object v; return d != null && d.TryGetValue(key, out v) ? v : null; }
  static void Log(string message) { try { Console.Error.WriteLine("ai-transcriber mcp: " + message); Console.Error.Flush(); } catch (Exception) { } }
 }
}
