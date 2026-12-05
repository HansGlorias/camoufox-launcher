// Camoufox.exe в корне проекта: запуск без консольного окна.
// Без аргументов (или с ключами окна -Select, -Page, -Tab) открывает окно
// лаунчера, с -Profile <имя> запускает личность через launch-camoufox.ps1
// (так работают ярлыки на рабочем столе); ошибку запуска показывает окном сообщения.
// Собирается csc из .NET Framework: Update-LauncherExe в camoufox-core.ps1.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: AssemblyTitle("Camoufox")]
[assembly: AssemblyProduct("Camoufox launcher")]
[assembly: AssemblyVersion("1.0.0.0")]

static class Program
{
    const string Title = "Camoufox";

    [STAThread]
    static int Main(string[] args)
    {
        string root = AppDomain.CurrentDomain.BaseDirectory;
        bool launch = false;
        string identity = null;
        for (int i = 0; i < args.Length; i++)
        {
            if (string.Equals(args[i], "-Profile", StringComparison.OrdinalIgnoreCase))
            {
                launch = true;
                if (i + 1 < args.Length) identity = args[i + 1];
            }
        }
        string script = Path.Combine(root, "launcher", launch ? "launch-camoufox.ps1" : "camoufox-gui.ps1");
        if (!File.Exists(script))
        {
            MessageBox.Show("Не найден " + script, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        var command = new StringBuilder("-NoProfile -ExecutionPolicy Bypass ");
        if (!launch) command.Append("-STA -WindowStyle Hidden ");
        command.Append("-File ").Append(Quote(script));
        foreach (string arg in args) command.Append(' ').Append(Quote(arg));

        var info = new ProcessStartInfo(PowerShellPath(), command.ToString());
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.WorkingDirectory = root;
        if (launch)
        {
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.StandardOutputEncoding = Encoding.UTF8;
            info.StandardErrorEncoding = Encoding.UTF8;
            info.EnvironmentVariables["CAMOUFOX_UTF8_OUTPUT"] = "1";
        }

        Process process;
        try { process = Process.Start(info); }
        catch (Exception e)
        {
            MessageBox.Show("Не удалось запустить PowerShell: " + e.Message, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        if (!launch)
        {
            // Окно живёт своей жизнью; ждём только раннего падения (до показа окна).
            if (process.WaitForExit(15000) && process.ExitCode != 0)
            {
                MessageBox.Show("Окно лаунчера не запустилось (код " + process.ExitCode + ").\n\n" +
                    "Запустите camoufox-gui.cmd, чтобы увидеть ошибку в консоли, или посмотрите " +
                    "%LOCALAPPDATA%\\Camoufox\\gui.log.", Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return process.ExitCode;
            }
            return 0;
        }

        Task<string> stderr = process.StandardError.ReadToEndAsync();
        Task<string> stdout = process.StandardOutput.ReadToEndAsync();
        if (!process.WaitForExit(180000)) return 0;
        Task.WaitAll(new Task[] { stderr, stdout }, 3000);
        if (process.ExitCode == 0) return 0;

        string details = Clean(stderr.IsCompleted ? stderr.Result : "");
        if (details.Length == 0) details = Clean(stdout.IsCompleted ? stdout.Result : "");
        if (details.Length == 0) details = "Код выхода " + process.ExitCode + ".";
        string head = identity != null ? "Не удалось запустить «" + identity + "»." : "Не удалось запустить Camoufox.";
        MessageBox.Show(head + "\n\n" + details, Title, MessageBoxButtons.OK, MessageBoxIcon.Error);
        return process.ExitCode;
    }

    static string PowerShellPath()
    {
        string path = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        return File.Exists(path) ? path : "powershell.exe";
    }

    // Строка для командной строки Windows (правила CommandLineToArgvW).
    static string Quote(string arg)
    {
        if (arg.Length > 0 && arg.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return arg;
        var sb = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in arg)
        {
            if (c == '\\') { slashes++; continue; }
            if (c == '"') { sb.Append('\\', slashes * 2 + 1).Append('"'); slashes = 0; continue; }
            sb.Append('\\', slashes).Append(c);
            slashes = 0;
        }
        sb.Append('\\', slashes * 2).Append('"');
        return sb.ToString();
    }

    // Убирает префиксы ERROR:/WARN: и пустые строки, режет слишком длинный текст.
    static string Clean(string text)
    {
        var sb = new StringBuilder();
        foreach (string raw in text.Replace("\r", "").Split('\n'))
        {
            string line = raw.TrimEnd();
            if (line.Length == 0) continue;
            if (line.StartsWith("ERROR: ")) line = line.Substring(7);
            else if (line.StartsWith("WARN: ")) line = "Замечание: " + line.Substring(6);
            sb.AppendLine(line);
        }
        string result = sb.ToString().Trim();
        return result.Length > 1500 ? result.Substring(0, 1500) + "…" : result;
    }
}
