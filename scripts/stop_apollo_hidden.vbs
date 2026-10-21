' Apollo Multi-Screen Bridge - Silent VBS Stop Trigger
' Terminates background supervisor and Sunshine instances without console window popup.

Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)

psScript = "C:\ApolloProject\stop_apollo_instances.ps1"
If Not fso.FileExists(psScript) Then
    psScript = fso.BuildPath(scriptDir, "..\..\stop_apollo_instances.ps1")
End If

cmd = """C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & psScript & """"

Set shell = CreateObject("WScript.Shell")
shell.Run cmd, 0, True
