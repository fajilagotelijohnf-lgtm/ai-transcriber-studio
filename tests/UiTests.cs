using System;
using System.IO;
using System.Linq;
using System.Drawing;
using System.Reflection;
using System.Windows.Forms;
using AITranscriberInstaller;
public partial class InstallerTests {
 static void Pump(System.Threading.Tasks.Task task){var until=DateTime.UtcNow.AddSeconds(15);while(!task.IsCompleted&&DateTime.UtcNow<until){Application.DoEvents();System.Threading.Thread.Sleep(5);}if(!task.IsCompleted)throw new Exception("UI test timed out");task.GetAwaiter().GetResult();}
 static void TestUi() {
  Application.EnableVisualStyles();
  using(var f=new SetupForm(Catalog.Embedded(),null)) {
   Check(f.SelectedModels.SequenceEqual(new[]{"small"}),"setup defaults to Small multilingual");
   f.ChooseModel("small",false); Check(!f.CanStart,"no models prevents install");
   f.ChooseModel("medium",true); Check(f.CanStart,"chosen model enables install");
   string folder=Path.Combine(Fixture(),"selected folder 日本語"); f.PickDirectory(folder); f.SetBusy(true); Check(!f.CanStart,"download disables duplicate install"); f.SetBusy(false); Check(f.CurrentDirectory==folder&&f.SelectedModels.Contains("medium"),"retry retains folder and selection");
   string results=Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"..","test-results"));
   f.StartPosition=FormStartPosition.Manual;f.Location=new Point(-30000,-30000);f.ShowInTaskbar=false;f.Show();f.PerformLayout();Application.DoEvents();
   Pump(f.RefreshModelsAsync());Check(f.Controls[0].Visible,"setup content visible before rendering");CheckSetupWording(f);
   using(var b=new Bitmap(f.Width,f.Height)) {f.DrawToBitmap(b,new Rectangle(Point.Empty,f.Size));b.Save(Path.Combine(results,"setup-100.png"));}
   f.Scale(new SizeF(1.5f,1.5f)); using(var b=new Bitmap(f.Width,f.Height)) {f.DrawToBitmap(b,new Rectangle(Point.Empty,f.Size));b.Save(Path.Combine(results,"setup-150.png"));}
   CheckSetupWording(f);
  }
  string installed=Path.Combine(Fixture(),"existing app");var http=new RoutingHttp();var c=FixtureCatalog(http);
  using(var tr=new Transfers(new System.Net.Http.HttpClient(http)))System.Threading.Tasks.Task.Run(()=>new Installation(tr,p=>{}).InstallAsync(new InstallRequest{Directory=installed,ModelIds=new[]{"small"}},c,null,System.Threading.CancellationToken.None)).GetAwaiter().GetResult();
  using(var f=new SetupForm(c,null)) {
   f.PickDirectory(installed);Pump(f.RefreshModelsAsync());
   Check(f.SelectedModels.Contains("small")&&f.CanStart,"setup can repair with existing valid Small without downloading another model");
  }
  using(var f=new SetupForm(c,installed)) {
   f.StartPosition=FormStartPosition.Manual;f.Location=new Point(-30000,-30000);f.ShowInTaskbar=false;f.Show();f.PerformLayout();Application.DoEvents();
   Pump(f.RefreshModelsAsync());CheckSetupWording(f);f.ChooseModel("small",true);
   Check(!f.SelectedModels.Contains("small"),"manager prevents selecting already-installed model");
  }
 }
 // Ruling 28 (owner, 2026-12-15): no ellipsis in any setup text, label-style text in Title Case, and no
 // grid cell cut to fit (a cut DataGridView cell ends in an ellipsis).
 static readonly string[] TitleMinor={"a","an","the","and","but","or","nor","so","yet","as","at","by","for","from","in","into","of","off","on","onto","out","over","per","to","via","with"};
 static string TitleCaseError(string text){
  var words=text.Split(new[]{' '},StringSplitOptions.RemoveEmptyEntries).Select(w=>w.Trim('(',')',',',';',':','&','/','\u2022')).Where(w=>w.Any(char.IsLetter)).ToArray();
  for(int i=0;i<words.Length;i++){
   string w=words[i];if(w.Any(char.IsDigit)||w.Contains("."))continue;
   bool edge=i==0||i==words.Length-1;
   foreach(var part in w.Split('-')){
    if(part.Length==0)continue;bool minor=TitleMinor.Contains(part.ToLowerInvariant());
    if(char.IsLower(part[0])&&(!minor||edge||w.Contains("-")))return w;
    if(!char.IsLower(part[0])&&minor&&!edge&&!w.Contains("-")&&part!=part.ToUpperInvariant())return w;
   }
  }
  return null;
 }
 static void CheckSetupWording(SetupForm f){
  var stack=new System.Collections.Generic.Stack<Control>();stack.Push(f);
  while(stack.Count>0){
   var c=stack.Pop();foreach(Control ch in c.Controls)stack.Push(ch);
   Check(!c.Text.Contains("...")&&!c.Text.Contains("\u2026"),"setup text has no ellipsis: "+c.Text);
   if(c is ButtonBase&&c.Text.Length>0)Check(TitleCaseError(c.Text)==null,"setup button or check box is Title Case: "+c.Text);
  }
  var heading=f.Controls[0].Controls[0].Controls[0].Text;
  Check(TitleCaseError(heading)==null,"setup heading is Title Case: "+heading);
  Check(!heading.Contains(" up "),"setup heading capitalises the verb particle (Set Up): "+heading);
  var grid=(DataGridView)typeof(SetupForm).GetField("models",BindingFlags.NonPublic|BindingFlags.Instance).GetValue(f);
  foreach(DataGridViewColumn col in grid.Columns) if(col.HeaderText.Length>0) Check(TitleCaseError(col.HeaderText)==null,"setup column header is Title Case: "+col.HeaderText);
  foreach(DataGridViewRow row in grid.Rows) for(int i=1;i<grid.Columns.Count;i++){
   string t=Convert.ToString(row.Cells[i].Value);if(string.IsNullOrEmpty(t))continue;
   if(i!=3)Check(TitleCaseError(t)==null,"setup grid cell is Title Case: "+t);
   var style=row.Cells[i].InheritedStyle;int w=grid.Columns[i].Width-style.Padding.Horizontal-9;
   var flags=TextFormatFlags.NoPrefix|(style.WrapMode==DataGridViewTriState.True?TextFormatFlags.WordBreak|TextFormatFlags.TextBoxControl:TextFormatFlags.SingleLine);
   var need=TextRenderer.MeasureText(t,style.Font,new Size(w,int.MaxValue),flags);
   Check(need.Width<=w&&need.Height<=row.Height-3,"setup grid cell is never cut: "+t+" needs "+need.Width+"x"+need.Height+" in "+w+"x"+(row.Height-3));
  }
 }
}
