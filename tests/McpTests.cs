using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using AITranscriberInstaller;
public partial class InstallerTests {
 static readonly UTF8Encoding Utf8NoBom=new UTF8Encoding(false);
 static string McpFixtures() { return Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"..","tests","fixtures","live-session")); }
 static Dictionary<string,object> McpJson(string s) { return (Dictionary<string,object>)new JavaScriptSerializer().DeserializeObject(s); }
 static string McpEsc(string s) { return s.Replace("\\","\\\\").Replace("\"","\\\""); }
 // A session folder named like the app's (<dest>\Recording_<stamp>_live) with a pointer file next to it.
 static string McpSession(string root,string stamp,string status,string transcript,out string pointer) {
  string dir=Path.Combine(root,"Recording_"+stamp+"_live");Directory.CreateDirectory(dir);
  if(status!=null)File.WriteAllText(Path.Combine(dir,"status.json"),status,Utf8NoBom);
  if(transcript!=null)File.WriteAllText(Path.Combine(dir,"transcript.md"),transcript,Utf8NoBom);
  pointer=Path.Combine(root,"current-session.json");
  File.WriteAllText(pointer,"{\"sessionDir\":\""+McpEsc(dir)+"\",\"status\":\"recording\",\"updated\":\"2026-12-11T14:41:05+08:00\"}\n",Utf8NoBom);
  return dir;
 }
 static string McpStatus(string start,bool recording,bool finished,string partial,string masterWav,string finalTranscript,string updated) {
  return "{\n  \"sessionStart\": \""+start+"\",\n  \"recording\": "+(recording?"true":"false")+",\n  \"finished\": "+(finished?"true":"false")+",\n"+
   "  \"language\": \"Taglish (tl)\",\n  \"languageLocked\": true,\n  \"model\": \"small\",\n  \"engine\": \"whisper-server\",\n  \"delaySeconds\": 1.8,\n"+
   "  \"partial\": \""+McpEsc(partial)+"\",\n  \"latestSnapshot\": \"\",\n  \"masterWav\": \""+McpEsc(masterWav)+"\",\n  \"finalTranscript\": \""+McpEsc(finalTranscript)+"\",\n"+
   "  \"transcriptPath\": \"\",\n  \"updated\": \""+updated+"\"\n}\n";
 }
 static void McpWav(string path,int seconds,bool patchHeader) {
  using(var fs=new FileStream(path,FileMode.Create,FileAccess.Write,FileShare.Read)) {
   int data=seconds*32000;var w=new BinaryWriter(fs);
   if(patchHeader){w.Write(Encoding.ASCII.GetBytes("RIFF"));w.Write(36+data);w.Write(Encoding.ASCII.GetBytes("WAVEfmt "));w.Write(16);w.Write((short)1);w.Write((short)1);w.Write(16000);w.Write(32000);w.Write((short)2);w.Write((short)16);w.Write(Encoding.ASCII.GetBytes("data"));w.Write(data);}
   else w.Write(new byte[44]);
   var buf=new byte[32000];
   for(int s=0;s<seconds;s++){for(int i=0;i<16000;i++){short v=(short)(s*100+i%100);buf[2*i]=(byte)v;buf[2*i+1]=(byte)(v>>8);}w.Write(buf);}
   w.Flush();
  }
 }
 static object McpToolCall(string pointer,string name,string args) {
  string reply=McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\""+name+"\",\"arguments\":"+args+"}}",pointer);
  var r=McpJson(reply);Check(r["jsonrpc"].Equals("2.0")&&Convert.ToInt32(r["id"])==7,"mcp "+name+" reply carries jsonrpc and id");
  return r["result"];
 }
 static string McpText(object result) { var c=(object[])((Dictionary<string,object>)result)["content"];var first=(Dictionary<string,object>)c[0];return (string)first["text"]; }
 static bool McpIsError(object result) { object e;return ((Dictionary<string,object>)result).TryGetValue("isError",out e)&&true.Equals(e); }

 static void TestMcp() {
  string fx=McpFixtures();
  string golden5=File.ReadAllText(Path.Combine(fx,"expected-last5.md"),Utf8NoBom),goldenAll=File.ReadAllText(Path.Combine(fx,"expected-all.md"),Utf8NoBom);
  var now=new DateTime(2026,12,11,14,41,5);
  Check(LiveSession.FormatForAi(fx,5,now)==golden5,"mcp transcript matches golden (last 5 min)");
  Check(LiveSession.FormatForAi(fx,0,now)==goldenAll,"mcp transcript matches golden (whole meeting)");
  Check(LiveSession.DefaultPointerPath().Equals(Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA"),"AITranscriberStudio","current-session.json"),StringComparison.OrdinalIgnoreCase),"mcp default pointer path");

  // ---- JSON-RPC ----
  string missing=Path.Combine(Fixture(),"no-such","current-session.json");
  var init=McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}",missing));
  var ir=(Dictionary<string,object>)init["result"];var si=(Dictionary<string,object>)ir["serverInfo"];
  Check((string)ir["protocolVersion"]=="2025-06-18"&&((Dictionary<string,object>)ir["capabilities"]).ContainsKey("tools")&&(string)si["name"]=="ai-transcriber"&&(string)si["version"]=="1.3.0","mcp initialize negotiates version");
  foreach(string v in new[]{"2024-11-05","2025-03-26","2025-11-25","2026-07-28"}) Check((string)((Dictionary<string,object>)McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\""+v+"\"}}",missing))["result"])["protocolVersion"]==v,"mcp initialize accepts "+v);
  Check((string)((Dictionary<string,object>)McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"1999-01-01\"}}",missing))["result"])["protocolVersion"]=="2026-07-28","mcp initialize falls back to 2026-07-28");
  var list=McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",missing));
  var tools=((object[])((Dictionary<string,object>)list["result"])["tools"]).Cast<Dictionary<string,object>>().ToArray();
  Check(string.Join(",",tools.Select(t=>(string)t["name"]).OrderBy(n=>n,StringComparer.Ordinal))=="get_audio_clip,get_latest_snapshot,get_live_transcript,get_session_info"&&tools.All(t=>t.ContainsKey("description")&&t.ContainsKey("inputSchema")),"mcp tools/list names four tools");
  var audioSchema=(Dictionary<string,object>)tools.First(t=>(string)t["name"]=="get_audio_clip")["inputSchema"];
  Check(((object[])audioSchema["required"]).Contains("last_minutes"),"mcp get_audio_clip requires last_minutes");
  var unknown=McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/list\"}",missing));
  Check(Convert.ToInt32(((Dictionary<string,object>)unknown["error"])["code"])==-32601&&Convert.ToInt32(unknown["id"])==4,"mcp unknown method -32601");
  Check(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",missing)==null,"mcp notification gets no reply");
  Check(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}",missing)==null,"mcp unknown notification gets no reply");
  Check(((Dictionary<string,object>)McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"ping\"}",missing))["result"]).Count==0,"mcp ping returns an empty result");
  Check(Convert.ToInt32(((Dictionary<string,object>)McpJson(McpServer.Handle("{not json",missing))["error"])["code"])==-32700,"mcp parse error -32700");
  Check(Convert.ToInt32(((Dictionary<string,object>)McpJson(McpServer.Handle("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"rm_rf\"}}",missing))["error"])["code"])==-32602,"mcp unknown tool -32602");

  // ---- no session ----
  foreach(string tool in new[]{"get_live_transcript","get_session_info","get_latest_snapshot"}) Check(McpText(McpToolCall(missing,tool,"{}"))==LiveSession.NoSession,"mcp no session ("+tool+")");
  Check(McpText(McpToolCall(missing,"get_audio_clip","{\"last_minutes\":1}"))=="No recorded session yet.","mcp no session (get_audio_clip)");
  Check(LiveSession.ResolveSessionDir(missing)==null,"mcp missing pointer resolves to no session");
  string gone=Fixture(),gonePointer=Path.Combine(gone,"current-session.json");
  File.WriteAllText(gonePointer,"{\"sessionDir\":\""+McpEsc(Path.Combine(gone,"deleted_live"))+"\",\"status\":\"finished\"}",Utf8NoBom);
  Check(LiveSession.ResolveSessionDir(gonePointer)==null&&McpText(McpToolCall(gonePointer,"get_live_transcript","{}"))==LiveSession.NoSession,"mcp pointer to a deleted folder is no session");
  File.WriteAllText(gonePointer,"garbage",Utf8NoBom);
  Check(LiveSession.ResolveSessionDir(gonePointer)==null,"mcp unreadable pointer is no session");

  // ---- tools over a copy of the fixture session ----
  string root=Fixture(),pointer;
  string dir=McpSession(root,"20261211_142100_000_abcd1234",File.ReadAllText(Path.Combine(fx,"status.json"),Utf8NoBom),File.ReadAllText(Path.Combine(fx,"transcript.md"),Utf8NoBom),out pointer);
  Check(LiveSession.ResolveSessionDir(pointer)==dir,"mcp pointer resolves the session folder");
  Check(McpText(McpToolCall(pointer,"get_session_info","{}"))==File.ReadAllText(Path.Combine(fx,"status.json"),Utf8NoBom),"mcp get_session_info returns raw status.json");
  // get_live_transcript reads the real clock: give the copy a fresh "updated" so it still counts as recording.
  string fixtureStatus=File.ReadAllText(Path.Combine(fx,"status.json"),Utf8NoBom);
  File.WriteAllText(Path.Combine(dir,"status.json"),fixtureStatus.Replace("\"updated\": \"2026-12-11T14:41:05+08:00\"","\"updated\": \""+DateTime.Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz",CultureInfo.InvariantCulture)+"\""),Utf8NoBom);
  string whole=McpText(McpToolCall(pointer,"get_live_transcript","{}"));
  Check(whole.StartsWith("# Live meeting transcript (whole meeting) \u2014 ")&&whole.Contains("[14:21:12] Okay, simulan")&&whole.Contains("] (ongoing \u2014 may change) so ang tanong ko lang is kung\n")&&!whole.Contains("Status:"),"mcp get_live_transcript without argument returns the whole session");
  File.WriteAllText(Path.Combine(dir,"status.json"),fixtureStatus,Utf8NoBom);
  var bad=McpToolCall(pointer,"get_live_transcript","{\"last_minutes\":-1}");
  Check(McpIsError(bad),"mcp negative last_minutes is a tool error");
  Check(McpIsError(McpToolCall(pointer,"get_audio_clip","{}"))&&McpIsError(McpToolCall(pointer,"get_audio_clip","{\"last_minutes\":0}")),"mcp get_audio_clip needs last_minutes >= 1");
  // Status.json is replaced atomically and transcript.md is held open for append by the app.
  using(new FileStream(Path.Combine(dir,"transcript.md"),FileMode.Open,FileAccess.Write,FileShare.ReadWrite|FileShare.Delete))
  using(new FileStream(Path.Combine(dir,"status.json"),FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete))
   Check(LiveSession.FormatForAi(dir,5,now)==golden5,"mcp reads files the app holds open");

  // ---- snapshots ----
  Check(LiveSession.LatestSnapshot(dir)==null&&McpText(McpToolCall(pointer,"get_latest_snapshot","{}"))=="No snapshot yet","mcp no snapshot yet");
  Directory.CreateDirectory(Path.Combine(dir,"snapshots"));
  byte[] jpgA={0xFF,0xD8,0xFF,0xE0,1,2,3,0xFF,0xD9},jpgB={0xFF,0xD8,0xFF,0xE0,9,8,7,0xFF,0xD9};
  string snapA=Path.Combine(dir,"snapshots","snap_143000.jpg"),snapB=Path.Combine(dir,"snapshots","snap_144000.jpg");
  File.WriteAllBytes(snapA,jpgA);File.WriteAllBytes(snapB,jpgB);File.SetLastWriteTimeUtc(snapA,DateTime.UtcNow.AddMinutes(-10));
  Check(LiveSession.LatestSnapshot(dir)==snapB,"mcp latest snapshot falls back to the newest file in snapshots");
  File.WriteAllText(Path.Combine(dir,"status.json"),File.ReadAllText(Path.Combine(fx,"status.json"),Utf8NoBom).Replace("C:\\\\Users\\\\demo\\\\Documents\\\\Recording_2026-12-11_14-21-00_live\\\\snapshots\\\\snap-1440.jpg",McpEsc(snapA)),Utf8NoBom);
  Check(LiveSession.LatestSnapshot(dir)==snapA,"mcp latest snapshot prefers status.json latestSnapshot");
  var img=(Dictionary<string,object>)((object[])((Dictionary<string,object>)McpToolCall(pointer,"get_latest_snapshot","{}"))["content"])[0];
  Check((string)img["type"]=="image"&&(string)img["mimeType"]=="image/jpeg"&&(string)img["data"]==Convert.ToBase64String(jpgA),"mcp get_latest_snapshot returns image content");
  // status.json may only point at <session>\snapshots\*.jpg; anything else falls back to the folder scan.
  string outside=Path.Combine(root,"secret.jpg"),notJpg=Path.Combine(dir,"snapshots","snap_145000.png");
  File.WriteAllBytes(outside,new byte[]{1,2,3});File.WriteAllBytes(notJpg,new byte[]{4,5,6});
  foreach(string badSnap in new[]{outside,notJpg,Path.Combine(dir,"snapshots","..","..","secret.jpg"),@"\\fixture.invalid\share\snapshots\a.jpg",@"\\?\"+snapA}) {
   File.WriteAllText(Path.Combine(dir,"status.json"),File.ReadAllText(Path.Combine(fx,"status.json"),Utf8NoBom).Replace("C:\\\\Users\\\\demo\\\\Documents\\\\Recording_2026-12-11_14-21-00_live\\\\snapshots\\\\snap-1440.jpg",McpEsc(badSnap)),Utf8NoBom);
   Check(LiveSession.LatestSnapshot(dir)==snapB,"mcp latest snapshot ignores a status.json path outside <session>\\snapshots\\*.jpg: "+badSnap);
  }

  // ---- the pointer's sessionDir must be a session folder (status.json) ----
  string nroot=Fixture(),npointer=Path.Combine(nroot,"current-session.json"),ndir=Path.Combine(nroot,"Recording_x_live");Directory.CreateDirectory(ndir);
  File.WriteAllText(npointer,"{\"sessionDir\":\""+McpEsc(ndir)+"\",\"status\":\"recording\"}",Utf8NoBom);
  McpWav(Path.Combine(nroot,"Recording_x.wav"),70,true);
  Check(LiveSession.ResolveSessionDir(npointer)==null&&McpText(McpToolCall(npointer,"get_audio_clip","{\"last_minutes\":1}"))==LiveSession.NoSession&&Directory.GetFiles(ndir).Length==0,"mcp writes no audio clip into a folder without status.json");
  // Ruling 30: the app swaps status.json with File.Replace about every second, and for a moment
  // it can be missing; a session folder whose status.json comes back within the retries is a session.
  string sroot30=Fixture(),spointer30=Path.Combine(sroot30,"current-session.json"),sdir30=Path.Combine(sroot30,"Recording_swap_live");Directory.CreateDirectory(sdir30);
  File.WriteAllText(spointer30,"{\"sessionDir\":\""+McpEsc(sdir30)+"\",\"status\":\"recording\"}",Utf8NoBom);
  var swap=new Thread(()=>{Thread.Sleep(60);File.WriteAllText(Path.Combine(sdir30,"status.json"),McpStatus("2026-12-11T14:21:00+08:00",true,false,"",Path.Combine(sroot30,"none.wav"),"","2026-12-11T14:22:10+08:00"),Utf8NoBom);});
  swap.Start();
  string resolved30=LiveSession.ResolveSessionDir(spointer30);swap.Join();
  Check(resolved30==sdir30,"mcp status.json missing for a moment (atomic swap) still resolves the session");
  File.Move(Path.Combine(sdir30,"status.json"),Path.Combine(sroot30,"status.moved"));
  string sdirStatus=Path.Combine(sdir30,"status.json");
  var swap3=new Thread(()=>{Thread.Sleep(60);File.Move(Path.Combine(sroot30,"status.moved"),sdirStatus);});
  swap3.Start();
  bool ok30;try{ok30=LiveSession.FormatForAi(sdir30,0,new DateTime(2026,12,11,14,22,10)).StartsWith("# Live meeting transcript (whole meeting)");}catch(FileNotFoundException){ok30=false;}
  swap3.Join();
  Check(ok30,"mcp FormatForAi rides out status.json missing for a moment");

  // ---- midnight ----
  string mroot=Fixture(),mpointer;
  string mdir=McpSession(mroot,"20261211_235000_000_mid00000",McpStatus("2026-12-11T23:50:00+08:00",true,false,"",Path.Combine(mroot,"none.wav"),"","2026-12-12T00:01:00+08:00"),
   "# Live transcript \u2014 2026-12-11 23:50\nModel: small \u00b7 Engine: whisper-server\n\n[23:55:00] too old\n[23:59:50] before midnight\n[00:00:10] after midnight\n",out mpointer);
  string mtext=LiveSession.FormatForAi(mdir,5,new DateTime(2026,12,12,0,1,0));
  Check(mtext.Contains("[23:59:50] before midnight\n")&&mtext.Contains("[00:00:10] after midnight\n")&&!mtext.Contains("too old"),"mcp transcript crosses midnight");
  Check(LiveSession.FormatForAi(mdir,1,new DateTime(2026,12,12,0,1,0))=="# Live meeting transcript (last 1 min) \u2014 12:01 AM\nLanguage: Taglish (tl) \u00b7 Model: small \u00b7 live ASR, may contain errors\n\n[00:00:10] after midnight\n","mcp cutoff after midnight is exact");
  File.WriteAllText(Path.Combine(mdir,"status.json"),McpStatus("2026-12-11T23:50:00+08:00",true,false,"",Path.Combine(mroot,"none.wav"),"","2026-12-12T00:30:00+08:00"),Utf8NoBom);
  Check(LiveSession.FormatForAi(mdir,1,new DateTime(2026,12,12,0,30,0)).EndsWith("\n\n(nothing new said in the last 1 min)\n"),"mcp empty window says nothing new");
  string eroot=Fixture(),epointer;
  string edir=McpSession(eroot,"20261211_100000_000_empty000",McpStatus("2026-12-11T10:00:00+08:00",true,false,"",Path.Combine(eroot,"none.wav"),"","2026-12-11T10:00:05+08:00"),"# Live transcript \u2014 2026-12-11 10:00\nModel: small \u00b7 Engine: whisper-server\n\n",out epointer);
  Check(LiveSession.FormatForAi(edir,5,new DateTime(2026,12,11,10,0,5)).EndsWith("\n\n(nothing said yet)\n"),"mcp empty session says nothing yet");

  // ---- audio clip while recording (zero header, file held open for writing) ----
  string aroot=Fixture(),apointer;
  string stamp="20261211_142100_000_wav00000",master=Path.Combine(aroot,"Recording_"+stamp+".wav");
  string adir=McpSession(aroot,stamp,McpStatus("2026-12-11T14:21:00+08:00",true,false,"",master,"","2026-12-11T14:22:10+08:00"),"# Live transcript \u2014 2026-12-11 14:21\nModel: small \u00b7 Engine: whisper-server\n\n",out apointer);
  McpWav(master,70,false);
  using(var holder=new FileStream(master,FileMode.Open,FileAccess.Write,FileShare.Read)) {
   var res=McpToolCall(apointer,"get_audio_clip","{\"last_minutes\":1}");
   Check(!McpIsError(res),"mcp get_audio_clip succeeds while the app writes the WAV");
   string clip=LiveSession.WriteAudioClip(adir,1);
   byte[] b=File.ReadAllBytes(clip),m=new byte[70*32000+44];
   using(var r=new FileStream(master,FileMode.Open,FileAccess.Read,FileShare.ReadWrite)) r.Read(m,0,m.Length);
   bool same=true;for(int i=0;i<60*32000&&same;i++) same=b[44+i]==m[44+10*32000+i];
   Check(Path.GetDirectoryName(clip)==adir&&System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(clip),@"^audio_last1min_\d{6}(_\d+)?\.wav$"),"mcp audio clip is written in the session folder");
   Check(b.Length==44+60*32000&&Encoding.ASCII.GetString(b,0,4)=="RIFF"&&BitConverter.ToInt32(b,4)==36+60*32000&&Encoding.ASCII.GetString(b,8,8)=="WAVEfmt "&&BitConverter.ToInt16(b,20)==1&&BitConverter.ToInt16(b,22)==1&&BitConverter.ToInt32(b,24)==16000&&BitConverter.ToInt32(b,28)==32000&&BitConverter.ToInt16(b,34)==16&&Encoding.ASCII.GetString(b,36,4)=="data"&&BitConverter.ToInt32(b,40)==60*32000,"mcp audio clip while recording is a valid 60 s WAV");
   Check(same,"mcp audio clip holds the last 60 s of the master WAV");
   string text=McpText(res);
   Check(text.Contains(Path.Combine(adir,"audio_last1min_"))&&text.Contains("60.0 s"),"mcp get_audio_clip text gives the path and duration");
   string full=LiveSession.WriteAudioClip(adir,5);
   Check(new FileInfo(full).Length==44+70*32000&&full!=clip,"mcp audio clip longer than the recording is the whole recording");
  }

  // ---- Ruling 33: a clip name the app's Copy audio takes between the free-name check and the open ----
  string rroot=Fixture();
  byte[] appClip=Encoding.ASCII.GetBytes("the app's clip");
  string taken1=Path.Combine(rroot,"audio_last1min_101010.wav"),taken2=Path.Combine(rroot,"audio_last1min_101010_2.wav");
  File.WriteAllBytes(taken1,appClip);File.WriteAllBytes(taken2,appClip);
  string got33;
  using(var fs33=LiveSession.CreateNewClipFile(rroot,"audio_last1min_101010",out got33)) Check(got33==Path.Combine(rroot,"audio_last1min_101010_3.wav")&&fs33.Length==0,"mcp clip file skips names already taken");
  File.Delete(got33);
  // "taken" always says free, as when the app creates the name right after the check: CreateNew collides and moves on.
  Func<string,bool> raced=p=>false;
  using(var fs33=LiveSession.CreateNewClipFile(rroot,"audio_last1min_101010",raced,out got33)) Check(got33==Path.Combine(rroot,"audio_last1min_101010_3.wav"),"mcp clip file moves to the next _N when CreateNew collides");
  File.Delete(got33);
  var src33=new MemoryStream(new byte[44+32000]);   // 1 s of audio, but 2 s asked: the copy fails part way
  bool threw33=false;
  try{LiveSession.WriteClip(rroot,"audio_last1min_101010",raced,src33,0,64000);}catch(IOException){threw33=true;}
  Check(threw33&&File.ReadAllBytes(taken1).SequenceEqual(appClip)&&File.ReadAllBytes(taken2).SequenceEqual(appClip)&&Directory.GetFiles(rroot).Length==2,"mcp a failed clip deletes only its own file, never the app's clip it collided with");
  src33.Position=0;
  string ok33=LiveSession.WriteClip(rroot,"audio_last1min_101010",raced,src33,0,32000);
  Check(ok33==Path.Combine(rroot,"audio_last1min_101010_3.wav")&&new FileInfo(ok33).Length==44+32000&&File.ReadAllBytes(taken1).SequenceEqual(appClip),"mcp clip after a collision is written under the next free name");

  // ---- Ruling 24: after Stop, "last N min" is cut from the recording end (master WAV length), not the clock ----
  string sroot=Fixture(),spointer;
  string sstamp="20261211_142100_000_stop0000",smaster=Path.Combine(sroot,"Recording_"+sstamp+".wav");
  string sdir=McpSession(sroot,sstamp,McpStatus("2026-12-11T14:21:00+08:00",false,true,"",Path.Combine(sroot,"moved-elsewhere.wav"),"C:\\rec\\Recording_x_Transcript.txt","2026-12-11T15:30:00+08:00"),
   File.ReadAllText(Path.Combine(fx,"transcript.md"),Utf8NoBom)+"\n--- recording finished ---\nFinal transcript: C:\\rec\\Recording_x_Transcript.txt\n",out spointer);
  using(var fs=new FileStream(smaster,FileMode.Create)){fs.SetLength(44+(long)(20*60+5)*32000);}
  string afterStop=golden5.Replace("[14:41:05] (ongoing \u2014 may change) so ang tanong ko lang is kung\n","")+"Status: recording finished \u2014 final transcript: C:\\rec\\Recording_x_Transcript.txt\n";
  Check(LiveSession.FormatForAi(sdir,5,new DateTime(2026,12,11,18,0,0))==afterStop,"mcp last N min after Stop is measured from the recording end (master WAV derived from the folder name)");
  Check(McpText(McpToolCall(spointer,"get_live_transcript","{\"last_minutes\":5}"))==afterStop,"mcp get_live_transcript after Stop matches Copy for AI");
  File.Delete(smaster);
  File.WriteAllText(Path.Combine(sdir,"status.json"),McpStatus("2026-12-11T14:21:00+08:00",false,true,"",Path.Combine(sroot,"moved-elsewhere.wav"),"C:\\rec\\Recording_x_Transcript.txt","2026-12-11T14:41:05+08:00"),Utf8NoBom);
  Check(LiveSession.FormatForAi(sdir,5,new DateTime(2026,12,11,18,0,0))==afterStop,"mcp without a master WAV falls back to status.json updated, not the clock");
  // status.json may only name the app's sibling master WAV (<parent>\<folder minus _live>.wav).
  string elsewhere=Path.Combine(Fixture(),"Recording_other.wav");McpWav(elsewhere,70,true);
  File.WriteAllText(Path.Combine(sdir,"status.json"),McpStatus("2026-12-11T14:21:00+08:00",false,true,"",elsewhere,"C:\\rec\\Recording_x_Transcript.txt","2026-12-11T14:41:05+08:00"),Utf8NoBom);
  Check(LiveSession.FormatForAi(sdir,5,new DateTime(2026,12,11,18,0,0))==afterStop&&McpIsError(McpToolCall(spointer,"get_audio_clip","{\"last_minutes\":1}"))&&Directory.GetFiles(sdir,"audio_*").Length==0,"mcp ignores a status.json masterWav that is not the session's sibling WAV");

  // ---- spec 5.5: after Save here the session is <folder>\<name> - Live with <folder>\<name>.wav ----
  string vroot=Fixture(),vdir=Path.Combine(vroot,"Meeting X - Live"),vwav=Path.Combine(vroot,"Meeting X.wav");
  Directory.CreateDirectory(vdir);
  File.WriteAllText(Path.Combine(vdir,"status.json"),McpStatus("2026-12-11T14:21:00+08:00",false,true,"",vwav,Path.Combine(vroot,"Meeting X - Transcript.txt"),"2026-12-11T15:30:00+08:00"),Utf8NoBom);
  File.WriteAllText(Path.Combine(vdir,"transcript.md"),"# Live transcript — 2026-12-11 14:21\nModel: small · Engine: whisper-server\n\n[14:21:05] isa\n\n--- recording finished ---\n",Utf8NoBom);
  McpWav(vwav,70,true);
  string vpointer=Path.Combine(vroot,"current-session.json");
  File.WriteAllText(vpointer,"{\"sessionDir\":\""+McpEsc(vdir)+"\",\"status\":\"finished\",\"updated\":\"2026-12-11T15:30:00+08:00\"}\n",Utf8NoBom);
  string vtext=LiveSession.FormatForAi(vdir,0,new DateTime(2026,12,11,18,0,0));
  var vres=McpToolCall(vpointer,"get_audio_clip","{\"last_minutes\":1}");
  string[] vclips=Directory.GetFiles(vdir,"audio_last1min_*.wav");
  Check(vtext.StartsWith("# Live meeting transcript (whole meeting) — 2:22 PM\n")&&!McpIsError(vres)&&McpText(vres).Contains("60.0 s")&&vclips.Length==1&&new FileInfo(vclips[0]).Length==44+60*32000,"mcp reads a moved \" - Live\" session");
  // status.json masterWav in the session's parent folder wins over the name derived from the folder.
  string oroot=Fixture(),opointer,ostamp="20261211_150000_000_otherwav";
  string owav=Path.Combine(oroot,"Other.wav");
  string odir=McpSession(oroot,ostamp,McpStatus("2026-12-11T15:00:00+08:00",false,true,"",owav,"","2026-12-11T16:00:00+08:00"),"# Live transcript — 2026-12-11 15:00\nModel: small · Engine: whisper-server\n\n",out opointer);
  McpWav(Path.Combine(oroot,"Recording_"+ostamp+".wav"),10,true);McpWav(owav,70,true);
  var ores=McpToolCall(opointer,"get_audio_clip","{\"last_minutes\":1}");
  string[] oclips=Directory.GetFiles(odir,"audio_last1min_*.wav");
  Check(!McpIsError(ores)&&McpText(ores).Contains("60.0 s")&&oclips.Length==1&&new FileInfo(oclips[0]).Length==44+60*32000,"status masterWav in the parent folder wins over the derived name");

  // ---- Stop pressed, final pass still running: recording false, finished false (parity with Copy for AI) ----
  string golden5Stopped=File.ReadAllText(Path.Combine(fx,"expected-stopped-last5.md"),Utf8NoBom);
  string troot=Fixture(),tpointer,tstamp="20261211_142100_000_stopped0";
  string tdir=McpSession(troot,tstamp,McpStatus("2026-12-11T14:21:00+08:00",false,false,"",Path.Combine(troot,"Recording_"+tstamp+".wav"),"","2026-12-11T14:41:07+08:00"),File.ReadAllText(Path.Combine(fx,"transcript.md"),Utf8NoBom),out tpointer);
  using(var fs=new FileStream(Path.Combine(troot,"Recording_"+tstamp+".wav"),FileMode.Create)){fs.SetLength(44+(long)(20*60+5)*32000);}
  Check(LiveSession.FormatForAi(tdir,5,new DateTime(2026,12,11,14,41,8))==golden5Stopped,"mcp stopped, final pass running matches golden (says so)");
  // Ruling 32: the app rewrites status.json every few seconds during the final pass (heartbeat), so a
  // stopped, unfinished session whose status.json is older than 30 s ended without finishing (crash).
  Check(LiveSession.FormatForAi(tdir,5,new DateTime(2026,12,11,14,41,35))==golden5Stopped,"mcp stopped, status.json updated 28 s ago is still in the final pass");
  Check(LiveSession.FormatForAi(tdir,5,new DateTime(2026,12,12,9,0,0))==golden5Stopped.Replace("Status: recording stopped — final transcript in progress\n","Status: recording stopped unexpectedly\n"),"mcp stopped with a stale status.json (crash during the final pass) says it stopped unexpectedly");

  // ---- crash: recording true but status.json not rewritten for > 30 s (it is rewritten every second while recording) ----
  string croot=Fixture(),cpointer,cstamp="20261211_142100_000_crash000";
  string cdir=McpSession(croot,cstamp,McpStatus("2026-12-11T14:21:00+08:00",true,false,"so ang tanong ko lang is kung",Path.Combine(croot,"Recording_"+cstamp+".wav"),"","2026-12-11T14:41:05+08:00"),File.ReadAllText(Path.Combine(fx,"transcript.md"),Utf8NoBom),out cpointer);
  using(var fs=new FileStream(Path.Combine(croot,"Recording_"+cstamp+".wav"),FileMode.Create)){fs.SetLength(44+(long)(20*60+5)*32000);}
  string crashed=golden5Stopped.Replace("Status: recording stopped \u2014 final transcript in progress\n","Status: recording stopped unexpectedly\n");
  Check(LiveSession.FormatForAi(cdir,5,new DateTime(2026,12,12,9,0,0))==crashed,"mcp stale recording session is cut from the WAV end, drops the ongoing line and says it stopped unexpectedly");
  string fresh=LiveSession.FormatForAi(cdir,0,new DateTime(2026,12,11,14,41,30));
  Check(fresh.EndsWith("[14:41:05] (ongoing — may change) so ang tanong ko lang is kung\n")&&!fresh.Contains("Status:"),"mcp status.json updated 25 s ago is still recording");

  // ---- finished: marker once, note and Final transcript lines appended on later calls ----
  string froot=Fixture(),fpointer;
  string fdir=McpSession(froot,"20261211_090000_000_fin00000",McpStatus("2026-12-11T09:00:00+08:00",false,true,"",Path.Combine(froot,"none.wav"),"","2026-12-11T09:10:00+08:00"),
   "# Live transcript \u2014 2026-12-11 09:00\nModel: small \u00b7 Engine: whisper-server\n\n[09:00:05] isa\n[09:00:09] dalawa\n\n--- recording finished ---\n[note] the live transcript did not finish\nFinal transcript: C:\\a\\first.txt\nFinal transcript: C:\\a\\second.txt\n[09:00:20] not a line\n",out fpointer);
  string fin=LiveSession.FormatForAi(fdir,0,new DateTime(2026,12,11,9,10,0));
  Check(fin.EndsWith("\n\n[09:00:05] isa\n[09:00:09] dalawa\nStatus: recording finished \u2014 final transcript: C:\\a\\second.txt\n"),"mcp finished session parses the closing lines robustly");
  // A session recorded before the English sweep ends with the old marker; it still reads as finished.
  string lroot=Fixture(),lpointer;
  string ldir=McpSession(lroot,"20261211_090000_000_fin00002",McpStatus("2026-12-11T09:00:00+08:00",false,true,"",Path.Combine(lroot,"none.wav"),"","2026-12-11T09:10:00+08:00"),
   "# Live transcript \u2014 2026-12-11 09:00\nModel: small \u00b7 Engine: whisper-server\n\n[09:00:05] isa\n\n--- tapos na ang recording ---\nFinal transcript: C:\\a\\old.txt\n[09:00:20] not a line\n",out lpointer);
  Check(LiveSession.FormatForAi(ldir,0,new DateTime(2026,12,11,9,10,0)).EndsWith("\n\n[09:00:05] isa\nStatus: recording finished \u2014 final transcript: C:\\a\\old.txt\n"),"mcp reads a session closed with the pre-English end marker");
  string froot2=Fixture(),fpointer2;
  string fdir2=McpSession(froot2,"20261211_090000_000_fin00001",McpStatus("2026-12-11T09:00:00+08:00",false,true,"",Path.Combine(froot2,"none.wav"),"","2026-12-11T09:10:00+08:00"),
   "# Live transcript \u2014 2026-12-11 09:00\nModel: small \u00b7 Engine: whisper-server\n\n[09:00:05] isa\n\n--- recording finished ---\n",out fpointer2);
  Check(LiveSession.FormatForAi(fdir2,0,new DateTime(2026,12,11,9,10,0)).EndsWith("[09:00:05] isa\nStatus: recording finished\n"),"mcp finished without a final path mirrors LiveFormat.ForAi");
  string partialLine="# Live transcript \u2014 2026-12-11 09:00\nModel: small \u00b7 Engine: whisper-server\n\n[09:00:05] isa\n[09:00:0";
  File.WriteAllText(Path.Combine(fdir2,"transcript.md"),partialLine,Utf8NoBom);
  File.WriteAllText(Path.Combine(fdir2,"status.json"),McpStatus("2026-12-11T09:00:00+08:00",true,false,"",Path.Combine(froot2,"none.wav"),"","2026-12-11T09:00:07+08:00"),Utf8NoBom);
  Check(LiveSession.FormatForAi(fdir2,0,new DateTime(2026,12,11,9,0,7)).EndsWith("\n\n[09:00:05] isa\n"),"mcp ignores a half-written last line");

  // ---- Run loop ----
  var output=new StringWriter();output.NewLine="\n";
  McpServer.Run(new StringReader("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n"),output,missing);
  string[] outLines=output.ToString().Split('\n');
  Check(outLines.Length==3&&outLines[2]==""&&outLines[0].Contains("\"id\":1")&&outLines[1].Contains("\"id\":2")&&!output.ToString().Contains("\r"),"mcp Run answers requests one line each until EOF");

  // ---- the real exe over real pipes (spec 5.9: stdio on the GUI-subsystem exe) ----
  string proot=Fixture(),exe=Path.Combine(proot,"AITranscriber.exe");
  File.Copy(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"AI-Transcriber-Setup.exe"),exe);
  var psi=new ProcessStartInfo(exe,"--mcp"){UseShellExecute=false,RedirectStandardInput=true,RedirectStandardOutput=true,RedirectStandardError=true,CreateNoWindow=true,WorkingDirectory=proot};
  psi.EnvironmentVariables["ATS_MCP_POINTER"]=pointer;
  using(var p=Process.Start(psi)) {
   var lines=new BlockingCollection<byte[]>();var err=new StringBuilder();
   p.ErrorDataReceived+=(s,e)=>{if(e.Data!=null)lock(err)err.AppendLine(e.Data);};p.BeginErrorReadLine();
   var reader=new Thread(()=>{var ms=new MemoryStream();var st=p.StandardOutput.BaseStream;int c;
    try{while((c=st.ReadByte())>=0){if(c=='\n'){lines.Add(ms.ToArray());ms=new MemoryStream();}else ms.WriteByte((byte)c);}}catch(IOException){}
    if(ms.Length>0)lines.Add(ms.ToArray());lines.CompleteAdding();});
   reader.IsBackground=true;reader.Start();
   try {
    var stdin=p.StandardInput.BaseStream;
    Func<string,byte[]> send=line=>{byte[] bytes=Utf8NoBom.GetBytes(line+"\n");stdin.Write(bytes,0,bytes.Length);stdin.Flush();byte[] got;if(!lines.TryTake(out got,5000))throw new Exception("FAIL mcp over real process pipes: no reply within 5 s to "+line+" stderr: "+err);return got;};
    byte[] r1=send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}");
    Check(r1.Length>0&&r1[0]==(byte)'{',"mcp over real process pipes: stdout is JSON without a BOM");
    Check(Utf8NoBom.GetString(r1).Contains("\"protocolVersion\":\"2025-06-18\""),"mcp over real process pipes: initialize answered");
    byte[] r2=send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    Check(Utf8NoBom.GetString(r2).Contains("get_live_transcript"),"mcp over real process pipes: tools/list answered");
    byte[] r3=send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_live_transcript\",\"arguments\":{\"last_minutes\":0}}}");
    Check(Utf8NoBom.GetString(r3).Contains("Nandito na ako, si Marco, at si Ate Ni\u00f1a"),"mcp over real process pipes: ATS_MCP_POINTER session is read as UTF-8");
    p.StandardInput.Close();
    Check(p.WaitForExit(5000)&&p.ExitCode==0,"mcp over real process pipes: closing stdin exits with code 0");
   } finally { if(!p.HasExited){try{p.Kill();}catch(Exception){}} }
  }
 }
}
