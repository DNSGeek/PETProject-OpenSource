# C64 IDE

## Features

- Supports BASIC and Assembly
- Full syntax highlighting for both BASIC and assembly
- Built in assembler
- Auto-disassembly if opening machine language files, with full illegal opcode support
- Line renumbering, including GOTO and GOSUB targets
- Disk browser: View directory, format disks, open files, send raw commands
- Built in search/replace with toggleable case sensitivity
- Up to about 28KB of space for source code (32KB on the C128)
- Many small quality of life enhancements to make writing code on a C64 nicer
- Fully self contained, does not depend on anything else. Runs perfectly on a stock C64.

## Usage

### Special Keys

- F1: Open the settings popup.
  - Change the colors
  - Change the drive to use for data. It starts as the drive PETProject was loaded from. The program disk must stay in that drive, since the modules load from it.
  - Toggle cursor blinking on or off.
- F2: Page Up - Go up an entire page of source code
- F3: Load - Load a file; BASIC, Assembly or compiled ML
- F4: Page Down - Go down an entire page of source code
- F5: Save - Save the current file
- F6: Load SEQ (source code/text) files
- F7: Quit
- F8: Open the modules chooser
  - Assemble: Assemble the current file into ML
  - Disassemble: Normally not needed to be invoked manually, will be run automatically if the IDE detects you're loading a compiled ML file.
  - Renumber: Renumbers your source code
  - Disk Utility: Browse the data disk
  - Run Script: Write automations scripts in BASIC with some extended keywords and run them.
- CTRL-F: Find. Open the find/replace module
- CTRL-L: Redraw the screen
- CTRL-N: New file. Clears out the editor and starts fresh
- CTRL-R: Shortcut for Run Script
- TAB: Complete the keyword. Pressing TAB will cycle through all of the completions.

If you attempt to do something destructive (new file, load file, quit) with unsaved changes, you will be prompted if you want to save first.

On long running tasks, the IDE will flash the top left character to let you know that it's working and not crashed.

### What the status row tells you

- **LOADING MODASM** (or another module name): the IDE is loading that module from the program disk. The row goes back to what it showed once the load is over.
- **A drive message in red**, such as `62,FILE NOT FOUND,00,00` or `26,WRITE PROTECT ON,18,00`: a load or save failed, and this is the drive's own explanation. `I/O ERROR` appears instead when the drive does not answer or reports nothing wrong.
- **BUFFER FULL**: there is no room left for what you typed, and it was not inserted. Delete something, or split the file.

### Moving up and down

Cursor up, cursor down, page up and page down remember the column you started in. Passing through a shorter line moves the cursor to the end of that line, and it returns to the original column on the next line that is long enough. Any other key makes the cursor's current column the new one to keep.

### BASIC programs from other machines

F3 recognizes a BASIC program whatever address it was saved from: `$0801` on a C64, and also `$1C01` (C128), `$1001` (VIC-20, Plus/4) or `$0401` (PET). It is shown as a listing instead of being disassembled. Only BASIC 2.0 keywords are turned back into the right words; where a program uses the extra keywords of BASIC 3.5 or 7.0, the listing shows wrong words or stray characters. Saving writes a C64 program at `$0801`.

## PLEASE NOTE:

Your experience will be much improved if you use a fastloader cartridge with this software.

To use just run LOAD"\*",8 and then RUN.
