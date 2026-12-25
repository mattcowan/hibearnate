# Hibearnate

Power profiles for Windows. A bear hibernates in winter and goes out to find food in spring. Hibearnate makes a Windows laptop do the same: the laptop hibernates when nobody uses it, and it stays awake while there is work.

Hibearnate is a tray app for a Windows laptop. It switches the power settings between "hibernate when I leave" and "stay awake while Claude Code works". It also restarts Explorer with one hotkey, and it restarts other apps from a list that you keep.

## Why it exists

Many Windows laptops have no classic sleep (S3). Their only sleep state is Modern Standby, which keeps the system partly awake. To find out if a laptop uses it, run `powercfg /a` and look for "Standby (S0 Low Power Idle)".

On the laptop where this app started, standby began after 60 minutes on AC power and never moved to hibernate. The network stayed on in standby. Background work continued, the fan ran, and the laptop was slow after it woke.

Hibernate stops all of this. But a long Claude Code task needs the laptop fully awake, even with the lid closed. This app gives one click for each case, plus an Auto mode that follows the Claude Code sessions.

## Requirements

- Windows 11. The app was tested on build 26200.
- Windows PowerShell 5.1 (`powershell.exe`). The app compiles its C# helper with the compiler that comes with it.
- Hibernate must be available. Run `powercfg /a` and look for "Hibernate" in the available states. If it is not there, run `powercfg /hibernate on` in an administrator terminal.
- Admin rights are not necessary for the app.

## Install

1. Open PowerShell in this directory.
2. Run `.\Install.ps1`.
3. Look for a green bear face in the notification area.

`Install.ps1` puts two shortcuts with the name **Hibearnate** on your computer:

- In the Startup folder, so the app starts at every login.
- In your Start menu, so Windows search finds the app. To start the app again after Exit, press the Windows key, type "hib", and press Enter.

The two shortcuts use the same command. This command runs PowerShell through `conhost.exe --headless`, so no console window opens. The shortcuts show the bear icon. `Install.ps1` writes this icon to `%LOCALAPPDATA%\Hibearnate\hibearnate.ico`. If it cannot write the icon, it shows a warning. The shortcuts then show the icon from an earlier install, or the console icon if there is no earlier icon.

Use `.\Install.ps1 -NoStart` to add the shortcuts without a start now. If you run `Install.ps1` again, it replaces the two shortcuts. It does not add more shortcuts.

Only one copy of the app runs at a time. If you start the app when it already runs, the second copy stops and the running app shows a note. Windows can hide this note when Do Not Disturb is on.

## Use

Click the tray icon with the left or the right mouse button to open the menu.

| Menu item | What it does |
| --- | --- |
| Away (lid hibernates) | Closing the lid hibernates. Idle standby turns into hibernate after 20 minutes. The network is off in standby. |
| Keep Working > For 20 minutes, 1 hour, 2 hours, 3 hours | Closing the lid does nothing. The laptop does not go to sleep. The screen still turns off on its normal timer. To keep the screen on, use Keep screen on. |
| Keep Working > Until I switch back | The same as above, with no time limit. |
| Auto (follow Claude and busy tools) | Keep Working while a Claude Code session or another tool is busy. Away when all are quiet. See [How Auto decides](#how-auto-decides). |
| Keep screen on > For 30 minutes, 1 hour, 2 hours, 4 hours, Until I switch back, Custom time... | The screen does not turn off on its timer. Thus, the lock that starts when the screen turns off does not occur. This works with Away, Keep Working and Auto. See [Keep the screen on](#keep-the-screen-on). |
| Keep screen on > Turn off | The screen turns off on its normal timer again. |
| Dashboard columns > (column) | Ticks or clears a column of the agent dashboard. A recent card in a ticked column keeps Auto awake. See [Choose the dashboard columns](#choose-the-dashboard-columns). |
| Restart Explorer | Restarts Explorer, the Start menu, and search. The hotkey is Ctrl+Alt+Shift+E. |
| Release stuck keys | Sends a key-up for each key that Windows reports as down. See [Release stuck keys](#release-stuck-keys). |
| Restart an app > (name) | Stops all the processes of an app in your list, then starts the app again. See [Restart other apps](#restart-other-apps). |
| Restart an app > Edit the list... | Opens your list in Notepad. |
| Open log | Opens the log in Notepad. |
| Exit (sets Away) | Puts the Away settings back and stops the app. |

The app always starts in Away. Keep Working and Auto last only until the next login.

In Keep Working, the menu marks the time that you chose, and the Keep Working item shows the time that is left.

The tooltip shows the mode in words. The icon also shows the mode:

- Green bear with closed eyes: Away. The bear sleeps, so the laptop hibernates when you leave.
- Red bear with open eyes: Keep Working.
- Orange bear: Auto. Its eyes are closed while Auto applies the Away settings, and open while Auto keeps the laptop awake.

A white badge in the lower right corner also marks Auto, so you can tell the modes apart without color.

### When Keep Working ends

When the timer ends, the app goes back to Away. When Auto sees that the work is done, it does the same. Then the app hibernates the laptop when nobody uses it:

- If the lid is closed, the app hibernates after 2 minutes with no keyboard or mouse input. If you closed the lid a moment ago, the app waits 1 minute first. Windows usually hibernates the laptop for the lid in that time.
- If the lid is open, the app hibernates after 10 minutes with no input.
- If somebody uses the keyboard or the mouse first, the app cancels the hibernate. This prevents a hibernate when the lid is closed on a dock.
- If the laptop woke less than 15 minutes ago, the app does not hibernate it. A hibernate that waited before the laptop slept is canceled. The Away timers of Windows apply instead. See [After a wake](#after-a-wake).

On battery, the charge can fall to 15% or less in Keep Working. Then the app goes back to Away and hibernates the laptop with the same idle rules. Auto does not go back to Keep Working while the charge stays at 15% or less. Windows also hibernates the laptop at 2% by itself.

### After a wake

The app never hibernates the laptop in the first 15 minutes after a wake. To change this time, change `WakeHoldMinutes` in `$Config`.

This rule is only for the app. Windows can still put the laptop to sleep, for example when you close the lid, or when the Away timer ends (5 minutes with no input on battery, 15 minutes on AC).

After each wake, the app writes to the log who asked for the sleep:

```
Sleep report: hibernate at 2026-12-24 23:10:05, asked for by the lid or the power button (Kernel-Power 42, reason 0), 3h 12m after the wake before it
```

The text after "asked for by" is one of these:

| Text | Meaning |
| --- | --- |
| Hibearnate itself | This app hibernated the laptop, because work ended. |
| the lid or the power button | You closed the lid or pressed the button. |
| the Windows idle timer | A timer of Windows ended with no input. |
| the program *name* | A different program asked Windows for the sleep. |
| heat | The laptop was too hot. See [Thermal hibernate report](#thermal-hibernate-report). |
| a low battery | Windows hibernated at its critical battery level. |
| an unknown cause | Windows gave a reason that the app does not know. The number is in the text. |

If the laptop goes to sleep again less than 5 minutes after a wake, and you did not close the lid or press a button, the app also writes a warning to the log and shows a notification. If you see this warning with "Hibearnate itself", it is an error in this app. Report it.

The app reads this from the System log. Microsoft does not document the reason numbers of Kernel-Power 42, so the text always gives the number.

### Keep the screen on

Windows turns off the screen after a time with no keyboard or mouse input. If Windows asks you to sign in after the screen turns off, the screen also locks. A screen reader test, for example an NVDA test with Guidepup, fails at the lock screen. Keep screen on stops the screen timer, so this lock does not occur. Other locks still occur. See the list below.

1. Open the tray menu and point to **Keep screen on**.
2. Click a time, or click **Until I switch back**.
3. For a different time, click **Custom time...**, type the number of minutes, and press Enter. The minimum is 1 minute. The maximum is 1440 minutes (24 hours). If you type a number out of this range, the app uses the nearest limit.

The menu marks your choice, and the Keep screen on item shows the time that is left. The tooltip starts with "Screen on".

Keep screen on stops:

- When the time ends. A note tells you.
- When you click **Keep screen on > Turn off**.
- On battery, when the charge falls to 15% or less. A note tells you.
- When the app stops.

Keep screen on is separate from Away, Keep Working and Auto. A change of mode does not stop it. Some rules apply:

- Keep screen on also stops idle sleep. On battery, the screen stays on until the charge falls to 15%. Do not leave **Until I switch back** on when you do not use the laptop.
- If the charge is already at 15% or less on battery, Keep screen on does not start. A note tells you.
- Keep screen on does not change the lid. In Away, closing the lid still hibernates the laptop. If you close the lid, use Keep Working too. Auto prevents the lid hibernate only while it keeps the laptop awake.
- After Keep Working ends, the app hibernates the laptop when nobody uses it. While Keep screen on is on, the app waits. When Keep screen on stops, the idle rules apply again.
- Windows+L still locks the screen.
- Keep screen on does not stop a screen saver. If your screen saver asks for a sign-in, it can still lock the screen.

Keep screen on changes no setting in the power plan. It sends a "display required" request to Windows. Windows removes the request when the app stops, also after a crash.

### How Auto decides

Auto checks every 10 seconds. Auto keeps the laptop awake if one of these is true:

- A tool reported that it is busy, and the time limit of the report did not end. See [Tell Auto that a tool is busy](#tell-auto-that-a-tool-is-busy). The [agent dashboard](https://github.com/mattcowan/agent-status-dashboard) is one of these tools. It reports while a recent card is in a column that you chose. See [Choose the dashboard columns](#choose-the-dashboard-columns).
- The process tree of a Claude session started a new process since the last check. A session that runs tools starts `bash`, `git`, and similar processes all the time. A quiet session starts none.
- The process tree of a Claude session used 2 seconds of CPU in the last 10 seconds. This catches a long build or test run.

A Claude session is a `claude.exe` process or a `node.exe` process that runs the Claude Code `cli.js`. The VS Code extension uses `claude.exe`. The `claude` command from `npm install -g` uses `node.exe`.

One signal is enough. Auto goes back to Away after 10 minutes with no signal. Auto stays awake for a maximum of 3 hours at a time. After that, it stays in Away until all signals are quiet, or until you use the laptop again after it slept for 10 minutes or more. The time that the laptop sleeps does not count toward the 3 hours. To start the 3 hours again at once, click **Auto** in the tray menu. While a signal is busy, the tooltip shows its name after "cap", for example "Auto, Away (cap; agent-dashboard-4787)".

Each signal has a gap:

- A busy report counts until its time limit ends, also if the tool stopped before without `-Done`.
- A dashboard card can stay in a watched column after its session stops. This also occurs when you interrupt a reply with Esc, because Claude Code sends no "stopped" event for an interrupt. The dashboard stops its report when the activity window of that column ends. You set the window in the dashboard. The default is 6 hours. To stop the report sooner, move the card to a column that is not watched, or send a new prompt in that session and let the reply end. To ignore the report, select Away in the tray menu.
- A Claude session uses almost no CPU while the model writes a reply. The process checks see only tool runs.
- A tool command that starts and stops between two checks is not seen.

The 10-minute quiet period and the dashboard report cover most of these gaps.

### Choose the dashboard columns

The agent dashboard decides which of its cards are busy. By default, only a card in its **Working** column with activity in the last 6 hours is busy. The dashboard's **⚙ Settings** dialog sets this time for each column. The tray menu does not change it. You can add other columns, for example a custom **Merging** column for a session that waits for a pull request.

To choose the columns, open the tray menu and point to **Dashboard columns**. The submenu shows the columns of the dashboard in board order. **Done** is not in the list. A tick shows each watched column. Click a column to tick it or to clear it. The dashboard saves the choice. The dashboard's **⚙ Settings** dialog changes the same setting.

- The submenu reads the columns each time that you open the menu. A new or renamed column shows at once.
- If you clear all columns, the dashboard never keeps Auto awake.
- The submenu sends the ticks that it showed when you opened the menu. If you change the setting in the dashboard while the menu is open, a click in the menu replaces that change. Open the menu again to see the current ticks.
- If the dashboard does not run, or `DashboardBase` has a wrong address, the submenu shows **Dashboard not running**. The log gives the address that it tried. If the dashboard is too old to have the setting, the submenu shows **Update the dashboard to choose columns**.
- If a program answers at the dashboard address but the read fails, the submenu shows **Dashboard not reachable. See the log.** The log gives the error.
- If the dashboard cannot save the choice, the tick does not change. A notification and the log tell you.

Hibearnate does not read the cards. It reads only the list of columns and the setting, and it writes only the setting. The 3-hour limit and the 10-minute quiet period apply to the dashboard report as to all other reports.

The dashboard address is `DashboardBase` in `$Config`, `http://127.0.0.1:4787` by default. To remove the submenu, set `DashboardBase` to `$null`.

### Tell Auto that a tool is busy

A long test run or a different agent tool can keep the laptop awake in Auto. The tool reports that it is busy, with a time limit. When the time limit ends, the report stops counting. Thus, a tool that stops or crashes cannot keep the laptop awake.

To report work, run `Busy.ps1` in this directory:

```powershell
.\Busy.ps1 -Name pytest -For 10m
```

| Parameter | What it does |
| --- | --- |
| `-Name` | The name of the tool. The tooltip and the log show this name. Use 1 to 24 letters, digits, `.`, `_`, or `-`. The first character must be a letter or a digit. |
| `-For` | The time limit: a whole number and `s`, `m`, or `h`. For example: `30s`, `10m`, or `2h`. The minimum is 30 seconds. The maximum is `AutoMaxMinutes` in `$Config`, 3 hours by default. |
| `-Done` | Removes the report of the tool. Use it in place of `-For`. |

A tool has one report at a time. A new report with the same name replaces the old report. For a long task, report again before the time limit ends. For example, report `-For 2m` one time each minute.

`-Done` removes only the report of that tool. Then Auto waits for the 10-minute quiet period, as it does for the other signals. A tool cannot tell Auto to go to Away. To go to Away at once, use the tray menu.

The reports have an effect only in Auto. In Away and in Keep Working, the app does not use them. A report counts toward the 3-hour limit of Auto.

If Hibearnate does not run, `Busy.ps1` writes the report and shows a warning. The exit code is 0. If Hibearnate runs under a different Windows account, `Busy.ps1` also shows a warning, because that app does not read your report. If the name or the time limit is not correct, or the report file cannot be written or removed, the exit code is 1. After a failed write, the old report of the tool can also be gone. Report again.

To run `Busy.ps1` from a program, use this command line:

```text
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\path\to\Busy.ps1 -Name pytest -For 2m
```

#### Write a report without PowerShell

The start of PowerShell takes some time. A program can write the report file itself. This is faster. The file is `%LOCALAPPDATA%\Hibearnate\leases\<Name>.json`, for example `pytest.json`:

```json
{ "Name": "pytest", "Until": "2026-10-20T14:30:00Z" }
```

- `Name` must be the same as the file name without `.json`. The rules for `-Name` apply.
- `Until` is the end of the time limit. Use ISO 8601 format with `Z` or with an offset, such as `+02:00`. In JavaScript, `new Date(Date.now() + 120000).toISOString()` gives this format.
- Write the text to a temporary file in the same folder first. Give the temporary file a name that ends in `.tmp`, for example `pytest.json.1234.tmp`. Then rename the temporary file to the report file. This prevents a read of a file that is only partly written. In Node.js, `fs.renameSync` replaces the old report file.
- The rename or the delete can fail for a short time while the app reads the file. In Node.js, the error code is then `EPERM` or `EBUSY`. Try again after 100 milliseconds. `Busy.ps1` tries 3 times.
- The app deletes a `.tmp` file that is older than 10 minutes. Thus, a temporary file that a crashed tool leaves stays only for a short time.
- To remove the report, delete the file.

The app counts a report for a maximum of 3 hours after the last write of its file, also if `Until` is later. If the last write time of the file is in the future, the app does not use the file. The app deletes a report file when its time limit ends. If a file is not correct, the app writes the problem to the log and does not use the file.

The folder is in your user profile. Other users and other computers cannot write to it. Administrators can.

### The Explorer hotkey

Press Ctrl+Alt+Shift+E to restart Explorer. The app owns the hotkey, so the hotkey works when the taskbar and the Start menu do not respond.

The restart closes all open File Explorer windows. The tray icon comes back by itself.

Each restart writes a line to the log. The line gives the Explorer uptime and memory, the time since the last wake from standby, and the time since the display came on. Use these lines to find out if the freezes follow standby or the display timer.

### Release stuck keys

Sometimes Windows reports a key as down when no key is pressed. For example, Left Alt stays down and the keyboard does not work correctly. The mouse still works. Click the tray icon, then click **Release stuck keys**.

The app reads the keys that Windows reports as down, and sends a key-up for each one. Then it shows a note:

- **Released: Left Alt.** The key is now up.
- **No keys were down.** The app sent nothing.
- **Still down: Left Alt.** The key-up did not release the key.

A key can stay down for two reasons. You can continue to hold the key, or the keyboard can continue to send it. Also, Windows can block a key-up from this app when a window that runs as administrator has the focus. If this occurs, click a different window and try again.

The app only sends key-ups. It does not send a key-down or a mouse button event, and it does not change Caps Lock, Num Lock or Scroll Lock. It reads the keys only when you click the item, and each click writes one line with the key names to the log.

If a stuck Windows key is released, the Start menu can open.

### Screen on/off loop warning

Sometimes the screen turns off and then comes on again by itself, again and again. A monitor, a dock or a cable can cause this, for example when a monitor goes to sleep and drops its connection. While this loop continues, the laptop cannot go into its low-power state, and it stays warm.

The app counts each time the screen turns off. If the screen turns off 8 times or more in 10 minutes, the app writes this line to the log:

```
WARNING: display loop, 8 offs in 10 minutes
```

The app also shows a notification. It shows the notification when the screen comes on again, so that the notification does not show while the screen is off. If the screen comes on again on a different day, the notification also gives the date. While the loop continues, the app writes the log line again one time each hour, with the count. It does not show a second notification. When the screen turns off fewer than 8 times in 10 minutes for 30 minutes, the app writes "Display loop ended" to the log. If a new loop starts after this, the app shows a new notification.

On the laptop where this app started, normal use turned the screen off at most 4 times in 10 minutes, and a loop turned it off 13 to 17 times. To change the limits, change the `DisplayLoop` values in the `$Config` block. The self-test does a check of the counter with made-up times.

### Restart other apps

Some apps stop working correctly until you restart them. For example, the custom buttons of a Logitech mouse can stop working until LG HUB restarts. LG HUB runs as several processes, so a restart in Task Manager takes many steps. A restart command does all the steps at once.

To add a command:

1. Open the menu and select Restart an app > Edit the list....
2. Add or change a command in the `Commands` list in Notepad. The first time, the `Commands` list is empty, and the LG HUB command is in the `Examples` list. The app does not use the `Examples` list. To use an example, move it into `Commands`.
3. Save the file.

The app reads the file again in 10 seconds, or when you open the menu. You do not have to restart the app.

The list is in `%LOCALAPPDATA%\Hibearnate\restart-commands.json`:

```json
{
    "Commands": [
        {
            "Name": "LG HUB",
            "Stop": [ "lghub_system_tray", "lghub_agent", "lghub" ],
            "Start": "C:\\Program Files\\LGHUB\\system_tray\\lghub_system_tray.exe",
            "Arguments": "--minimized",
            "WaitSeconds": 2,
            "Hotkey": "Ctrl+Alt+Shift+L"
        }
    ]
}
```

| Field | Necessary | What it does |
| --- | --- | --- |
| `Name` | Yes | The text in the menu. |
| `Stop` | Yes | The process names to stop, as Task Manager shows them on the Details tab. The `.exe` is optional. The app stops every process with each name. Wildcards are not permitted. |
| `Start` | No | The program to start after the stop. Use a full path to a program file, or a program name that Windows finds, such as `notepad.exe`. Write each `\` as `\\`. You can use variables such as `%LOCALAPPDATA%`. Without `Start`, the command only stops the processes. |
| `Arguments` | No | The arguments for the program. |
| `WaitSeconds` | No | The time to wait between the stop and the start, from 0 to 30 seconds. The default is 2. Some apps need this time to release their devices. |
| `Hotkey` | No | A global hotkey, for example `Ctrl+Alt+Shift+L`. Use one key and one or more of `Ctrl`, `Alt`, `Shift`, and `Win`. |

To find the start command of an app that starts at login, look in Task Manager > Startup apps (right-click a column heading and add the Command line column), or in the registry at `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`. The command line is a program path in quotes, followed by the arguments. Put the path in `Start` without the quotes, and put the rest in `Arguments`.

The app stops the names in the order of the list. Put a launcher first, so it cannot start its child processes again during the stop. The app continues to stop processes until no process with a name in the list runs. If a process starts again, the app stops it again. After 10 seconds, the app stops these tries and writes the names of the processes that still run to the log. When all the processes are stopped, the app waits for `WaitSeconds`, and then it starts the program.

If a process does not stop, the app does not start the program. This prevents a second copy of the app next to a copy that does not respond. The notification and the log tell you which process did not stop. Do not put a process in `Stop` that the app cannot stop, such as `lghub_updater`. If you do, the command never starts the program.

Task Manager shows other names on the Processes tab. For LG HUB, "LGHUB Agent" is `lghub_agent`, "G HUB" is `lghub`, and "LGHUB Updater" is `lghub_updater`. Use the names from the Details tab.

Each restart writes a line to the log and shows a notification. If a process does not stop, or the program does not start, the notification tells you to look in the log. The tray menu and the other hotkeys work during a restart. The app does one restart at a time. If you exit Hibearnate during a restart, the app does not start the program.

If the app cannot find the program in `Start`, the app stops nothing and shows a notification. This prevents a stop that the app cannot undo. The app cannot find the program in these cases: a full path with no file, a variable that is not set, or a relative path such as `.\app.exe`.

Some limits:

- The app cannot stop a process that runs as administrator, as SYSTEM, or as a service. Admin rights are necessary for this. For example, `lghub_updater` is part of a service, so the LG HUB command does not stop it.
- The app never stops itself or the process that started it. A command cannot stop `conhost` or `OpenConsole`, because the app runs in a console host, and a stop of the console host also stops the app.
- If another app uses the hotkey, the menu shows "(hotkey unavailable)". The menu item still works.
- The `Hotkey` cannot use a modifier key, such as `ShiftKey` or `LWin`, as its key.

If the file has an error, the app shows a notification and writes the error to the log. The result depends on the error:

- If the app cannot read the file, for example because of a JSON syntax error, the menu shows no commands.
- If a command has no `Name`, no `Stop` names, a wildcard or a path in `Stop`, or a console host in `Stop`, the command is not in the menu. The other commands stay.
- If a `Hotkey` is not correct, the command stays in the menu without a hotkey.
- If a `WaitSeconds` is not correct, the app uses 2.
- If the app cannot find the program in `Start`, the command stays in the menu. Only the log tells you, because you can install the program later.

### Thermal hibernate report

When a laptop gets too hot, the platform can tell Windows to hibernate. Windows writes Kernel-Power event 88 to the System log. If a driver stops the hibernate, the power can go off before the hibernate is complete. Then the laptop looks as if it turned off for no reason.

When the app starts, and each time the laptop wakes, the app reads the System log for these events since its last check. This does not need administrator rights. For each new event, the app writes one line to the log:

```
WARNING: thermal hibernate at 2026-12-14 17:36:43, zone Intel(R) Innovation Platform Framework: TMEM, _HOT=361, driver vpcivsp stopped the transition, the power went off before it finished
```

- **zone** is the temperature sensor that started the hibernate.
- **_HOT** is the limit of that sensor, as Windows writes it. The unit is not documented. The value 361 is possibly in kelvin (88 degrees Celsius).
- **driver** is a driver that stopped the transition in the minute after the event (Kernel-Power 40), before the next thermal hibernate or resume (Kernel-Power 107). Some drivers stop most sleep transitions, so the app does not use a Kernel-Power 40 that comes later.
- **the power went off before it finished** shows when the next start wrote Kernel-Power 41 (unexpected shutdown) during a hibernate. All of these conditions are necessary:
  - The Kernel-Power 41 has `SleepInProgress` set (not 0).
  - The Kernel-Power 41 comes in the 24 hours after the event.
  - No Kernel-Power 107 (resume) and no other thermal hibernate comes between the two events. A resume means that the hibernate finished.

The app also shows one notification for each check, for example: "The laptop hibernated because of heat (memory sensor) at 17:32. A driver (vpcivsp) blocked it. 4 times in 90 days. See the log."

The System log keeps only some weeks of events on some laptops. So the app keeps its own record of the events of the last 90 days and the time of its last check, in `%LOCALAPPDATA%\Hibearnate\thermal-events.json`. The app does not report an event two times, also after a restart. On its first start, the app records the events that are in the System log and writes them to the log, but it does not show a notification for them. If the record is damaged, the app writes a warning to the log and starts a new record in the same way. It shows a notification only for the events after the last change to the damaged file.

If one check finds more than one thermal hibernate, the notification gives the time and the sensor of the first one. Then a driver or a power loss can be of a different one, so the text says "one of them". The log has the details of each event.

After a wake, the app reads the System log again one minute later. Windows can write the event to the log after the first read. The app does not report an event two times.

The read stops after 500 ms. If the read fails, the app writes one warning to the log and tries again each minute, a maximum of 5 times. Then it tries again at the next wake, with a new warning and 5 new tries. If the System log has more than 1000 Kernel-Power events for the period, the app reads only the newest 1000 and writes a warning to the log.

The self-test shows the thermal hibernates of the last 90 days.

### Warnings

The app looks for problems at each check, every 10 seconds. It writes each new problem to the log as `ALERT`, and it shows a notification. If the screen is off, the notification waits until the screen comes on. The app shows a notification for the same problem at most one time in 4 hours.

| Id | Problem | Ends |
| --- | --- | --- |
| `memory` | For 2 minutes, 95% of the RAM is in use, or 90% of the memory that Windows can give is committed. The text names the 3 programs that use the most. | Below 90% and 85% |
| `disk` | The system disk has less than 5 GB free. | At 6 GB |
| `battery` | The battery is at 25% or less while the app keeps the laptop awake. | When the laptop is on AC, or the app goes to Away |
| `cap-soon` | Auto reaches its 3-hour limit in 15 minutes or less, and a tool is busy. | At the limit, or after 10 minutes with no signal |
| `capped` | Auto reached its limit, and a tool is still busy. | See [How Auto decides](#how-auto-decides) |
| `resleep` | The laptop went to sleep again right after a wake. | After 24 hours |
| `heat` | The laptop hibernated because of heat. | After 24 hours |
| `display-loop` | The screen turns off and on again by itself. | After 30 quiet minutes |
| `settings` | A different program changed the power settings of the app. For example, the lid can do nothing although the app shows Away. | When the settings are correct again |
| `stopped` | The app was stopped by force while it kept the laptop awake. | After 24 hours |
| `app-errors` | A part of the app fails again and again. The other parts continue. | When the part works again |
| `baseline` | The app could not record the original settings, so it changes nothing. | When the record is written |

If you get the `settings` warning, choose the mode again in the tray menu. Then the app writes its settings again. The app does not do this by itself, because a new power plan can be your choice.

To change the limits, change the values in the `$Config` block.

### Status file

The app writes what it does to `%LOCALAPPDATA%\Hibearnate\status.json`. The [agent dashboard](https://github.com/mattcowan/agent-status-dashboard) shows this. Other tools on the laptop can read the file too.

The app writes the file at each change, and at least one time each minute. If `WrittenAt` is more than 3 minutes old and `Running` is `true`, the app stopped without a clean exit, or the laptop slept.

```json
{
  "Version": 1,
  "Running": true,
  "Pid": 1234,
  "StartedAt": "2026-12-24T08:00:00Z",
  "Mode": "Auto",
  "Effective": "KeepWorking",
  "KeepUntil": null,
  "Busy": "the agent dashboard",
  "Capped": false,
  "CapAt": "2026-12-24T14:10:00Z",
  "HibernatePending": false,
  "ScreenOn": false,
  "LidOpen": true,
  "OnAC": false,
  "LastWakeAt": "2026-12-24T11:02:10Z",
  "LastSleep": {
    "At": "2026-12-24T09:30:00Z", "Kind": "hibernate", "Cause": "lid",
    "Text": "the lid or the power button (Kernel-Power 42, reason 0)", "AwakeSeconds": 5400
  },
  "ThermalCount": 4,
  "ThermalDays": 90,
  "Alerts": [
    { "Id": "battery", "Level": "warning", "Text": "Battery at 24% while...", "Since": "2026-12-24T11:40:00Z" }
  ],
  "BatteryPercent": 24,
  "Memory": { "UsedPercent": 61, "CommitPercent": 55, "TotalMb": 32300, "FreeMb": 12600 },
  "Disk": { "Drive": "C:", "FreeGb": 120.4, "TotalGb": 475.0 },
  "WrittenAt": "2026-12-24T11:45:30Z"
}
```

- All times are in UTC. A value that is not known is `null`.
- `Mode` is `Away`, `KeepWorking` or `Auto`. `Effective` is the profile that is applied now: `Away`, `KeepWorking`, or `None` when the app changed nothing.
- `Cause` is `lid`, `button`, `idle`, `standby`, `battery`, `heat`, `app` (this app), `program` or `other`.
- `Level` is `warning` or `critical`.
- `Running` is `false` after a clean exit.
- A later version can add fields. If a field changes its meaning, `Version` changes.

The file has no folder names, no window titles and no text from a session. It has program names only when the memory is almost full. The folder is in your user profile, so other users cannot read it. Administrators can.

## How it works

The app changes four settings on the active power plan. It changes the AC value and the DC value together.

| Setting | Away | Keep Working | Example: before install |
| --- | --- | --- | --- |
| Lid close action | Hibernate | Do nothing | Hibernate |
| Sleep after | 15 min AC, 5 min DC | Never | 60 min AC, 5 min DC |
| Hibernate after standby | 20 min | 20 min | Never |
| Network in standby | Off | Off | On AC, managed DC |

The last column shows the values on the laptop where this app started. They are different on other laptops. The app records the real values on its first start (see [Remove](#remove)).

In Keep Working, the app also holds a "system required" request. This request stops idle sleep. Windows removes the request when the app stops.

The Keep Working values for the lid and for sleep stay in the power plan after the app stops. So the app puts the Away values back when it stops:

- When you use Exit in the tray menu.
- When `Uninstall.ps1` asks the app to stop.
- When Windows signs you out, restarts, or shuts down.
- When the app stops because of an error in the script.

If something stops the app by force in Keep Working, the lid stays ignored. This includes Task Manager and a crash of PowerShell itself. The next start of the app puts Away back and shows a warning, and the app starts at each login. The agent dashboard also shows a warning when the app stops in this way. To fix it at once, start the app again or run `.\Restore-Baseline.ps1`.

The app reads and writes the settings through the `powrprof` API in `Hibearnate.cs`. It does not parse the output of `powercfg`. On some laptops, `powercfg /query` hides the lid close action, and only `powercfg /qh` shows it. The API sees hidden settings, and it does not depend on the display language.

After each change, the app reads every value back. If a value did not change, the app writes a warning to the log and shows a notification.

The log is at `%LOCALAPPDATA%\Hibearnate\power-profiles.log`. When the log is larger than 1 MB, the app renames it to `power-profiles.log.old` and starts a new one.

## Configure

Change the values in the `$Config` block at the top of `Hibearnate.ps1`. Then use Exit in the tray menu and start the app again.

To tune Auto, start the app with `-TraceAuto`. The app then writes the Auto inputs to the log at every check.

To test the settings without the tray, run `.\Hibearnate.ps1 -SelfTest`. It applies both profiles, reads them back, samples the Claude Code sessions, and shows the busy reports with their problems and the watched dashboard columns. It also shows the restart commands and the errors in the list, the memory use, and the sleeps of the last 24 hours with who asked for them. It leaves the laptop in Away. If the tray app runs, the self-test stops with an error. Use Exit in the tray menu first.

## Remove

1. Run `.\Uninstall.ps1`.

This removes the Startup shortcut, the Start menu shortcut and the bear icon, and asks the app to stop. The app puts the Away values back before it stops. If the app does not stop in 20 seconds, the script stops it by force and shows a warning. Then the script puts back the settings that the app recorded before its first start, and removes the record. Use `.\Uninstall.ps1 -KeepSettings` to keep the Away values and the record.

If the script cannot stop the app, for example because the app does not answer and you did not start it with the shortcut, it stops with an error. It does not change the power settings or the record. Select **Exit** in the tray menu, or end the `powershell.exe` process of the app in Task Manager. Then run `Uninstall.ps1` again.

If a self-test runs, `Uninstall.ps1` stops with an error and changes nothing. Wait for the self-test to end, then run `Uninstall.ps1` again. The self-test puts the Away values back when it ends, and these values can replace the settings that the script put back.

`Uninstall.ps1` removes the status file. It does not remove your list of restart commands.

To put back only the settings, run `.\Restore-Baseline.ps1`. This script uses `powercfg` directly, so it works if the app does not. If `powercfg` fails, the script names each setting that it did not restore.

The app records the original values to `%LOCALAPPDATA%\Hibearnate\baseline.json` the first time it starts, before it changes a setting. The app writes the file completely or not at all, and it never overwrites the file. If the file does not exist or is damaged, `Restore-Baseline.ps1` changes nothing and shows a warning. If the app finds a damaged file when it starts, it shows a notification. If the app cannot write the file, it changes no setting and shows a notification. It tries again every 10 seconds, and it applies Away when the file is written.

## Files

| File | Purpose |
| --- | --- |
| `Hibearnate.ps1` | The tray app. |
| `Hibearnate.cs` | Native helpers: power settings, the requests that keep the system and the screen on, hotkeys, lid and display events, Claude Code activity, stuck keys, memory use, the System log read for sleeps and thermal hibernates. |
| `Health.ps1` | Finds out who asked for a sleep, and decides when a problem is a warning. |
| `BearIcon.ps1` | Draws the bear for the tray and for the shortcut icon. |
| `Busy.ps1` | Tells Auto that a tool is busy, for a time limit. |
| `restart-commands.example.json` | The first content of your list of restart commands. |
| `Install.ps1` | Adds the Startup shortcut and the Start menu shortcut, and starts the app. |
| `Uninstall.ps1` | Removes the shortcuts, stops the app, and restores the settings. |
| `Restore-Baseline.ps1` | Puts back the settings that the app recorded before its first start. |
| `LICENSE` | The MIT License. |

## License

Hibearnate is available under the [MIT License](LICENSE).
