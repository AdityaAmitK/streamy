!macro customInstall
  WriteRegStr SHCTX "Software\Classes\streamy" "" "URL:Streamy"
  WriteRegStr SHCTX "Software\Classes\streamy" "URL Protocol" ""
  WriteRegStr SHCTX "Software\Classes\streamy\DefaultIcon" "" '$"$INSTDIR\${APP_EXECUTABLE_FILENAME}$",0'
  WriteRegStr SHCTX "Software\Classes\streamy\shell\open\command" "" '$"$INSTDIR\${APP_EXECUTABLE_FILENAME}$" $"%1$"'
!macroend

!macro customUnInstall
  ReadRegStr $0 SHCTX "Software\Classes\streamy\shell\open\command" ""
  StrCmp $0 '$"$INSTDIR\${APP_EXECUTABLE_FILENAME}$" $"%1$"' 0 +2
    DeleteRegKey SHCTX "Software\Classes\streamy"
!macroend
