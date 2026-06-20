-- BibSummary — summarize the linked PDF(s) of the selected BibDesk publication(s)
-- and attach each summary back as a linked Markdown file.
--
-- All configuration (provider, model, API keys, prompt) lives in the companion
-- shell script's config file — NOT in here. See README.md.
--
-- Install: run ./install.sh, which compiles this to BibSummary.scpt in
--   ~/Library/Application Support/BibDesk/Scripts/
-- and places the helper in
--   ~/Library/Application Support/BibSummary/bibsummary.sh

property scriptTitle : "BibSummary"
property autoFileAfterLinking : true -- let BibDesk move/rename the .md per your auto-file format
property debugDialogs : true -- true = modal dialogs you can read; set false for quiet notifications

on run
	tell application "BibDesk"
		if (count of documents) is 0 then
			my notify("No bibliography document is open.")
			return
		end if
		set pubList to selection of front document
	end tell
	
	if pubList is {} then
		my notify("Select at least one publication first.")
		return
	end if
	
	set total to count of pubList
	set okCount to 0
	repeat with thePub in pubList
		try
			my summarizePub(thePub)
			set okCount to okCount + 1
		on error errMsg
			my notify("Error: " & errMsg)
		end try
	end repeat
	my notify("Finished " & okCount & " of " & total & " summaries.")
end run

on summarizePub(thePub)
	tell application "BibDesk"
		set theDoc to front document
		set theKey to cite key of thePub
		-- Capture a stable handle so we can re-find the pub after the shell call.
		set thePubId to missing value
		try
			set thePubId to id of thePub
		end try
		set theTitle to ""
		try
			set theTitle to value of field "Title" of thePub
		end try
		set theFiles to linked files of thePub
	end tell
	
	if theFiles is {} then error "No linked file on " & theKey
	
	-- Prefer the first linked PDF; fall back to the first linked file.
	set pdfPath to ""
	repeat with f in theFiles
		set p to POSIX path of f
		if (p ends with ".pdf") or (p ends with ".PDF") then
			set pdfPath to p
			exit repeat
		end if
	end repeat
	if pdfPath is "" then set pdfPath to POSIX path of (item 1 of theFiles)
	
	-- Run the helper. It lives in a sibling support folder (NOT the Scripts
	-- folder, so it doesn't show up as its own entry in BibDesk's Scripts menu).
	set supportDir to (POSIX path of (path to application support folder from user domain)) & "BibSummary/"
	set helper to supportDir & "bibsummary.sh"
	set cmd to quoted form of helper & " " & ¬
		quoted form of pdfPath & " " & ¬
		quoted form of theKey & " " & ¬
		quoted form of theTitle
	set mdPath to do shell script cmd -- prints the .md path; throws with stderr on failure
	
	-- Re-resolve the publication by id (the loop reference can go stale across
	-- the shell call), link the summary, then optionally auto-file it.
	-- BibDesk stores linked files as macOS aliases, so add an alias (with fallbacks).
	tell application "BibDesk"
		if thePubId is not missing value then
			set theTarget to publication id thePubId of theDoc
		else
			set theTarget to thePub
		end if

		set linkedOK to false
		try
			add (POSIX file mdPath as alias) to beginning of linked files of theTarget
			set linkedOK to true
		end try
		if not linkedOK then
			try
				add (POSIX file mdPath) to beginning of linked files of theTarget
				set linkedOK to true
			end try
		end if
		if not linkedOK then
			-- last resort: append to the property directly
			set linked files of theTarget to ((linked files of theTarget) & {(POSIX file mdPath as alias)})
		end if

		if autoFileAfterLinking then
			try
				tell theTarget to auto file
			end try
		end if
	end tell
end summarizePub

on notify(theMsg)
	if debugDialogs then
		display dialog (scriptTitle & ": " & theMsg) buttons {"OK"} default button "OK"
	else
		display notification theMsg with title scriptTitle
	end if
end notify
