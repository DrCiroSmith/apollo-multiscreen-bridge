Set WshShell = CreateObject("WScript.Shell")
WshShell.CurrentDirectory = "C:\ApolloProject\Apollo"
WshShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""C:\ApolloProject\stop_apollo_instances.ps1""", 0, True
