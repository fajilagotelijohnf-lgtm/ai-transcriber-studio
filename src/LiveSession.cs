using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
namespace AITranscriberInstaller {
 // View of a live session folder written by the app (LiveStore in
 // resources\Transcriber-UI.ps1): status.json, transcript.md, snapshots\ and the
 // master WAV next to the folder. It only reads them, except WriteAudioClip (get_audio_clip),
 // which saves the requested clip as a new WAV in the session folder. Paths in status.json
 // are used only inside that session.
 // FormatForAi is a port of AudioEngine.LiveFormat.ForAi and must stay byte-identical to
 // it (golden files in tests\fixtures\live-session).
 public static class LiveSession {
  public const string NoSession = "No recorded session yet.";
  const string EndMarker = "--- recording finished ---";
  // Sessions recorded before the English sweep (Task 25b) end with this marker; it still counts.
  const string LegacyEndMarker = "--- tapos na ang recording ---";
  const string FinalPrefix = "Final transcript: ";
  const long TicksPerSample = 625;          // 10^7 / 16000
  // status.json is rewritten every second while recording, and every ~2 s after Stop until the
  // final pass finishes (LiveStore heartbeat); older than this on an unfinished session means
  // the app ended without finishing (crash, End task, power loss).
  const int StaleSeconds = 30;
  static readonly CultureInfo En = new CultureInfo("en-US");
  static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

  sealed class Line { public DateTime WallClock; public string Text; }
  sealed class State {
   public string Dir; public DateTime Start; public bool Recording, Finished, Crashed; public DateTime? Updated;
   public string Language = "", Model = "", Partial = "", FinalTranscript = "", LatestSnapshot = "", MasterWav = "";
   public List<Line> Lines = new List<Line>();
  }

  public static string DefaultPointerPath() {
   string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
   if (string.IsNullOrEmpty(local)) local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
   return Path.Combine(local, "AITranscriberStudio", "current-session.json");
  }

  public static string ResolveSessionDir(string pointerPath) {
   try {
    if (string.IsNullOrEmpty(pointerPath) || !File.Exists(pointerPath)) return null;
    var json = ParseObject(ReadText(pointerPath));
    string dir = json == null ? null : Str(json, "sessionDir");
    // Only a session folder (the app writes status.json first) is read or written into.
    if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return null;
    // The app swaps status.json with File.Replace about every second, and for a moment it
    // can be missing: retry like ReadShared before calling the folder "no session".
    string status = Path.Combine(dir, "status.json");
    for (int attempt = 0; !File.Exists(status); attempt++) {
     if (attempt >= 5) return null;
     Thread.Sleep(40);
    }
    return dir;
   } catch (Exception e) {
    if (e is IOException || e is UnauthorizedAccessException || e is ArgumentException || e is InvalidOperationException || e is NotSupportedException) return null;
    throw;
   }
  }

  // The raw status.json text (get_session_info).
  public static string ReadStatusText(string sessionDir) { return ReadText(Path.Combine(sessionDir, "status.json")); }

  public static string FormatForAi(string sessionDir, int lastMinutes, DateTime nowLocal) {
   State s = Load(sessionDir);
   DateTime now = nowLocal;
   if (!s.Finished && s.Updated.HasValue && (nowLocal - s.Updated.Value).TotalSeconds > StaleSeconds) {
    // Recording or in the final pass, but the app stopped writing: it is gone. Cut from the WAV
    // end and drop the frozen ongoing line (MCP only; Copy for AI runs inside the app, so it
    // never sees this state).
    s.Recording = false; s.Crashed = true; s.Partial = "";
   }
   if (s.Finished || !s.Recording) {
    // After Stop "last N min" is cut from the end of the recording, as Copy for AI
    // does (whole-second session start + recorded samples / 16000 s).
    long samples;
    string wav = MasterWavPath(s);
    if (wav != null && (samples = WavSamples(new FileInfo(wav).Length)) > 0) now = s.Start.AddTicks(samples * TicksPerSample);
    else if (wav == null && s.Updated.HasValue) now = s.Updated.Value;
   }
   DateTime partialTime = (s.Recording && !s.Finished && s.Updated.HasValue) ? s.Updated.Value : now;
   return Format(s, lastMinutes, now, partialTime);
  }

  // Port of LiveFormat.ForAi; the ongoing line carries partialTime (status.json "updated").
  static string Format(State s, int lastMinutes, DateTime nowLocal, DateTime partialTime) {
   StringBuilder sb = new StringBuilder(4096);
   string range = lastMinutes <= 0 ? "whole meeting" : "last " + lastMinutes.ToString(CultureInfo.InvariantCulture) + " min";
   sb.Append("# Live meeting transcript (").Append(range).Append(") — ").Append(nowLocal.ToString("h:mm tt", En)).Append('\n');
   sb.Append("Language: ").Append(s.Language).Append(" · Model: ").Append(s.Model).Append(" · live ASR, may contain errors\n");
   sb.Append('\n');
   DateTime cutoff = lastMinutes <= 0 || (nowLocal - DateTime.MinValue).TotalMinutes <= lastMinutes ? DateTime.MinValue : nowLocal.AddMinutes(-lastMinutes);
   int count = 0;
   foreach (Line l in s.Lines) {
    if (l.WallClock < cutoff) continue;
    sb.Append('[').Append(l.WallClock.ToString("HH:mm:ss", CultureInfo.InvariantCulture)).Append("] ").Append(l.Text).Append('\n');
    count++;
   }
   if (!string.IsNullOrEmpty(s.Partial)) {
    sb.Append('[').Append(partialTime.ToString("HH:mm:ss", CultureInfo.InvariantCulture)).Append("] (ongoing — may change) ").Append(s.Partial).Append('\n');
    count++;
   }
   if (count == 0) {
    if (s.Lines.Count > 0 && lastMinutes > 0) sb.Append("(nothing new said in the last ").Append(lastMinutes.ToString(CultureInfo.InvariantCulture)).Append(" min)\n");
    else sb.Append("(nothing said yet)\n");
   }
   if (s.Finished) {
    if (string.IsNullOrEmpty(s.FinalTranscript)) sb.Append("Status: recording finished\n");
    else sb.Append("Status: recording finished — final transcript: ").Append(s.FinalTranscript).Append('\n');
   }
   else if (s.Crashed) sb.Append("Status: recording stopped unexpectedly\n");
   else if (!s.Recording) sb.Append("Status: recording stopped — final transcript in progress\n");
   return sb.ToString();
  }

  public static string LatestSnapshot(string sessionDir) {
   string fromStatus = null;
   try { fromStatus = Load(sessionDir).LatestSnapshot; } catch (Exception) { }   // best effort: fall back to the folder
   if (IsSessionSnapshot(sessionDir, fromStatus) && File.Exists(fromStatus)) return fromStatus;
   string dir = Path.Combine(sessionDir, "snapshots");
   if (!Directory.Exists(dir)) return null;
   string best = null; DateTime bestTime = DateTime.MinValue;
   foreach (string f in Directory.GetFiles(dir, "*.jpg")) {
    DateTime t = File.GetLastWriteTimeUtc(f);
    if (best == null || t > bestTime || (t == bestTime && string.CompareOrdinal(f, best) > 0)) { best = f; bestTime = t; }
   }
   return best;
  }

  // Only <sessionDir>\snapshots\*.jpg, compared as full paths, so "..", other folders,
  // shares and device paths are never opened (or even probed) on status.json's word.
  static bool IsSessionSnapshot(string sessionDir, string path) {
   if (string.IsNullOrEmpty(path) || path.StartsWith(@"\\?\", StringComparison.Ordinal) || path.StartsWith(@"\\.\", StringComparison.Ordinal)) return false;
   try {
    string full = Path.GetFullPath(path);
    string dir = Path.GetFullPath(Path.Combine(sessionDir, "snapshots")).TrimEnd('\\') + "\\";
    return full.StartsWith(dir, StringComparison.OrdinalIgnoreCase) && full.IndexOf('\\', dir.Length) < 0 && full.EndsWith(".jpg", StringComparison.OrdinalIgnoreCase);
   } catch (Exception) { return false; }
  }

  public static byte[] ReadShared(string path) {
   for (int attempt = 0; ; attempt++) {
    try {
     using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
      var ms = new MemoryStream();
      fs.CopyTo(ms);
      return ms.ToArray();
     }
    } catch (Exception e) {
     // status.json is replaced atomically (File.Replace); a reader can hit the swap.
     if (!(e is IOException || e is UnauthorizedAccessException) || attempt >= 5) throw;
     Thread.Sleep(40);
    }
   }
  }

  // Writes the last N minutes of the master WAV (16 kHz mono PCM) into the session
  // folder, like Copy audio, and returns its path. The master WAV may still be
  // recording (zero header, growing): its data is everything after byte 44.
  public static string WriteAudioClip(string sessionDir, int lastMinutes) {
   if (lastMinutes < 1) throw new ArgumentOutOfRangeException("lastMinutes", "last_minutes must be at least 1.");
   State s = Load(sessionDir);
   string wav = MasterWavPath(s);
   if (wav == null) throw new FileNotFoundException("This session has no audio file.");
   FileStream src = null;
   for (int attempt = 0; src == null; attempt++) {
    try { src = new FileStream(wav, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16); }
    catch (IOException) { if (attempt >= 5) throw; Thread.Sleep(40); }
   }
   using (src) {
    long total = WavSamples(src.Length);
    if (total <= 0) throw new InvalidOperationException("No audio yet.");
    long from = Math.Max(0L, total - (long)lastMinutes * 60L * 16000L);
    long dataBytes = (total - from) * 2;
    if (dataBytes > int.MaxValue - 36) throw new InvalidOperationException("The audio clip is too long.");
    string stamp = DateTime.Now.ToString("HHmmss", CultureInfo.InvariantCulture);
    string baseName = "audio_last" + lastMinutes.ToString(CultureInfo.InvariantCulture) + "min_" + stamp;
    return WriteClip(sessionDir, baseName, File.Exists, src, from, dataBytes);
   }
  }

  // Writes the WAV header and dataBytes of src (from sample `from` after the 44-byte header)
  // into a new <dir>\<baseName>[_N].wav and returns its path. On failure it deletes only the
  // file it created itself, never one another writer (the app's Copy audio) owns.
  internal static string WriteClip(string dir, string baseName, Func<string, bool> taken, Stream src, long from, long dataBytes) {
   string path;
   FileStream dst = CreateNewClipFile(dir, baseName, taken, out path);   // throws before any file is ours
   bool complete = false;
   try {
    using (dst) {
     var w = new BinaryWriter(dst);
     w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write((int)(36 + dataBytes)); w.Write(Encoding.ASCII.GetBytes("WAVE"));
     w.Write(Encoding.ASCII.GetBytes("fmt ")); w.Write(16); w.Write((short)1); w.Write((short)1);
     w.Write(16000); w.Write(32000); w.Write((short)2); w.Write((short)16);
     w.Write(Encoding.ASCII.GetBytes("data")); w.Write((int)dataBytes);
     w.Flush();
     src.Position = 44 + from * 2;
     byte[] buf = new byte[1 << 16];
     long left = dataBytes;
     while (left > 0) {
      int r = src.Read(buf, 0, (int)Math.Min(buf.Length, left));
      if (r <= 0) throw new IOException("The master WAV ended early.");
      dst.Write(buf, 0, r);
      left -= r;
     }
    }
    complete = true;
    return path;
   } finally {
    if (!complete) { try { File.Delete(path); } catch (Exception) { } }   // never leave a truncated wav behind
   }
  }

  internal static FileStream CreateNewClipFile(string dir, string baseName, out string path) { return CreateNewClipFile(dir, baseName, File.Exists, out path); }

  // Opens a new <dir>\<baseName>.wav (or _2, _3, ...) with CreateNew. The app's Copy audio uses
  // the same names, so a name it creates between the `taken` check and the open is skipped too.
  internal static FileStream CreateNewClipFile(string dir, string baseName, Func<string, bool> taken, out string path) {
   for (int n = 1; ; n++) {
    path = Path.Combine(dir, n == 1 ? baseName + ".wav" : baseName + "_" + n.ToString(CultureInfo.InvariantCulture) + ".wav");
    if (taken(path)) continue;
    try { return new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, 1 << 16); }
    catch (IOException e) {
     // ERROR_FILE_EXISTS / ERROR_ALREADY_EXISTS: someone else has this name now; anything else is a real failure.
     int code = e.HResult & 0xFFFF;
     if ((code != 80 && code != 183 && !File.Exists(path)) || n >= 1000) throw;
    }
   }
  }

  static long WavSamples(long fileLength) { return Math.Max(0L, (fileLength - 44) / 2); }

  // The session's master WAV (spec 5.5; the app's twin is Get-SessionMasterWav, same rule):
  // 1. status.json "masterWav" when it is a rooted local .wav (no \\?\, \\.\ or \\ prefix) in the
  //    session folder's parent and exists (Save here writes the moved name there);
  // 2. else the sibling named from the folder: <dest>\Recording_<stamp>_live <-> Recording_<stamp>.wav,
  //    <dest>\<name> - Live <-> <name>.wav, when it exists;
  // 3. else null. Any other masterWav (another folder, a share, a device path) is ignored.
  static string MasterWavPath(State s) {
   string dir = s.Dir.TrimEnd('\\', '/');
   string name = Path.GetFileName(dir), parent = Path.GetDirectoryName(dir);
   if (string.IsNullOrEmpty(parent)) return null;
   string fromStatus = StatusMasterWav(parent, s.MasterWav);
   if (fromStatus != null) return fromStatus;
   string baseName = null;
   if (name.EndsWith("_live", StringComparison.OrdinalIgnoreCase)) baseName = name.Substring(0, name.Length - 5);
   else if (name.EndsWith(" - Live", StringComparison.OrdinalIgnoreCase)) baseName = name.Substring(0, name.Length - 7);
   if (baseName == null) return null;
   string derived = Path.Combine(parent, baseName + ".wav");
   return File.Exists(derived) ? derived : null;
  }

  static string StatusMasterWav(string parent, string wav) {
   if (string.IsNullOrEmpty(wav) || !wav.EndsWith(".wav", StringComparison.OrdinalIgnoreCase) || !Path.IsPathRooted(wav)) return null;
   if (wav.StartsWith(@"\\?\", StringComparison.Ordinal) || wav.StartsWith(@"\\.\", StringComparison.Ordinal) || wav.StartsWith(@"\\", StringComparison.Ordinal) || wav.StartsWith("//", StringComparison.Ordinal)) return null;
   try {
    string full = Path.GetFullPath(wav);
    string wavDir = Path.GetDirectoryName(full);
    if (full.StartsWith(@"\\", StringComparison.Ordinal) || wavDir == null) return null;
    if (!string.Equals(wavDir.TrimEnd('\\', '/'), Path.GetFullPath(parent).TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase)) return null;
    return File.Exists(full) ? full : null;
   } catch (Exception) { return null; }   // invalid characters and the like: not a usable path
  }

  static State Load(string sessionDir) {
   var s = new State { Dir = sessionDir };
   var st = ParseObject(ReadStatusText(sessionDir));
   if (st == null) throw new InvalidDataException("status.json is not a JSON object.");
   DateTime start;
   if (!TryTime(Str(st, "sessionStart"), out start)) throw new InvalidDataException("status.json has no sessionStart.");
   s.Start = start;
   DateTime updated;
   if (TryTime(Str(st, "updated"), out updated)) s.Updated = updated;
   s.Recording = true.Equals(Get(st, "recording"));
   s.Finished = true.Equals(Get(st, "finished"));
   s.Language = Str(st, "language") ?? ""; s.Model = Str(st, "model") ?? "";
   s.Partial = Str(st, "partial") ?? ""; s.FinalTranscript = Str(st, "finalTranscript") ?? "";
   s.LatestSnapshot = Str(st, "latestSnapshot") ?? "";
   s.MasterWav = Str(st, "masterWav") ?? "";
   string md = Path.Combine(sessionDir, "transcript.md");
   if (File.Exists(md)) ParseTranscript(ReadText(md), s);
   if (s.Finished) s.Partial = "";
   return s;
  }

  // transcript.md: 3 header lines, "[HH:mm:ss] text" lines, then once finished a blank
  // line, the end marker, an optional note and "Final transcript: <path>" lines (Finish
  // is repeatable, so later calls may append more of those). Only complete lines count.
  static void ParseTranscript(string text, State s) {
   int end = text.LastIndexOf('\n');
   if (end < 0) return;
   string[] rows = text.Substring(0, end).Split('\n');
   TimeSpan prev = s.Start.TimeOfDay; DateTime day = s.Start.Date;
   bool closed = false; string finalFromMd = null;
   for (int i = 0; i < rows.Length; i++) {
    string row = rows[i].TrimEnd('\r');
    if (closed) { if (row.StartsWith(FinalPrefix, StringComparison.Ordinal) && row.Length > FinalPrefix.Length) finalFromMd = row.Substring(FinalPrefix.Length); continue; }
    if (row == EndMarker || row == LegacyEndMarker) { closed = true; continue; }
    TimeSpan tod;
    if (row.Length < 11 || row[0] != '[' || row[9] != ']' || row[10] != ' ' || !TimeSpan.TryParseExact(row.Substring(1, 8), "hh\\:mm\\:ss", CultureInfo.InvariantCulture, out tod)) continue;
    if (tod < prev) day = day.AddDays(1);   // crossed midnight
    prev = tod;
    s.Lines.Add(new Line { WallClock = day + tod, Text = row.Substring(11) });
   }
   if (closed) s.Finished = true;
   if (string.IsNullOrEmpty(s.FinalTranscript) && finalFromMd != null) s.FinalTranscript = finalFromMd;
  }

  static string ReadText(string path) {
   string t = Utf8.GetString(ReadShared(path));
   return t.Length > 0 && t[0] == '﻿' ? t.Substring(1) : t;
  }

  // Clock time as the app wrote it ("yyyy-MM-ddTHH:mm:sszzz", local with offset).
  static bool TryTime(string iso, out DateTime value) {
   DateTimeOffset dto;
   value = DateTime.MinValue;
   if (string.IsNullOrEmpty(iso) || !DateTimeOffset.TryParse(iso, CultureInfo.InvariantCulture, DateTimeStyles.None, out dto)) return false;
   value = dto.DateTime;
   return true;
  }

  internal static Dictionary<string, object> ParseObject(string json) {
   return new JavaScriptSerializer { MaxJsonLength = int.MaxValue }.DeserializeObject(json) as Dictionary<string, object>;
  }
  static object Get(Dictionary<string, object> d, string key) { object v; return d.TryGetValue(key, out v) ? v : null; }
  static string Str(Dictionary<string, object> d, string key) { return Get(d, key) as string; }
 }
}
