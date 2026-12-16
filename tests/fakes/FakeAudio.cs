// The one copy of the fake live audio source, shared by tests\Test-LiveEngine.ps1 and tests\Test-CloudEngine.ps1.
// Each suite appends this text to its own fakes source and compiles both as one unit (Add-Type -TypeDefinition),
// so this file has no using directives and names every type in full.
// It sits in tests\fakes (not tests\) because Build.ps1 compiles every tests\*.cs into InstallerTests.
namespace TestFakes
{
    // Serves a PCM array as if it were being recorded, at `speed` x realtime; stops growing at endAt (-1: the whole array).
    public sealed class FakeAudio : AudioEngine.ILiveAudio
    {
        readonly short[] _pcm; readonly double _speed; readonly long _limit; readonly System.Diagnostics.Stopwatch _sw = System.Diagnostics.Stopwatch.StartNew();
        public FakeAudio(short[] pcm, double speed, long endAt) { _pcm = pcm; _speed = speed; _limit = (endAt < 0 || endAt > pcm.Length) ? pcm.Length : endAt; }
        public long Available { get { long a = (long)(_sw.Elapsed.TotalSeconds * 16000.0 * _speed); return a > _limit ? _limit : a; } }
        public bool Ended { get { return Available >= _limit; } }
        public int Read(long from, short[] dst, int count)
        {
            long av = Available;
            if (from < 0 || count <= 0 || from >= av) return 0;
            int n = (int)System.Math.Min(System.Math.Min((long)count, av - from), (long)dst.Length);
            System.Array.Copy(_pcm, from, dst, 0, n);
            return n;
        }
    }
}
