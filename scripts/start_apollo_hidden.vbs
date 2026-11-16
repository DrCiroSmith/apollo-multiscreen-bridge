Set WshShell = CreateObject("WScript.Shell")
WshShell.CurrentDirectory = "C:\ApolloProject\Apollo"
WshShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\ApolloProject\run_workstation_bridge.ps1""", 0, False
