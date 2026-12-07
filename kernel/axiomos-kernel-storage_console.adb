with AxiomOS.Architecture;
with AxiomOS.HAL.Console;
with AxiomOS.HAL.CPU;
with AxiomOS.IO.Handles;
with AxiomOS.IO.Streams;
with AxiomOS.Kernel.State;
with AxiomOS.Kernel.Users;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.VFS.Mounts;
package body AxiomOS.Kernel.Storage_Console is
   use type U32, U64;
   Slot_Path : constant String := "/etc/user-note";
   Slot_Size : constant := 128;
   Help : constant String := "show | save TEXT | read PATH OFFSET COUNT | write PATH OFFSET TEXT | " &
     "create PATH | grow PATH LENGTH | remove PATH | uname -a | halt";
   Line : String (1 .. Slot_Size + 156);
   Length : Natural := 0;
   Valid : Boolean := True;
   Active : Boolean := False;
   Table : IO.Handle_Table;

   function Read_Line return Boolean is
      Byte : U32;
   begin
      for Attempt in 1 .. 64 loop
         Byte := HAL.CPU.Serial_Try_Get;
         if Byte = 256 then return False;
         elsif Byte = 10 or else Byte = 13 then
            if Length > 0 or else not Valid then
               HAL.Console.Line (""); return True;
            end if;
         elsif Byte = 8 or else Byte = 127 then
            if Length > 0 and then Valid then
               Length := Length - 1;
               HAL.Console.Put (ASCII.BS & ' ' & ASCII.BS);
            end if;
         elsif Byte in 32 .. 126 then
            if Length = Line'Length then Valid := False;
            else
               Length := Length + 1;
               Line (Line'First + Length - 1) := Character'Val (Byte);
               HAL.CPU.Serial_Put (Byte);
            end if;
         end if;
      end loop;
      return False;
   end Read_Line;

   function Decimal (Text : String; Value : out U64) return Boolean is
      Digit : U64;
   begin
      Value := 0;
      if Text'Length = 0 then return False; end if;
      for Symbol of Text loop
         if Symbol not in '0' .. '9' then return False; end if;
         Digit := U64 (Character'Pos (Symbol) - Character'Pos ('0'));
         if Value > (U64 (I64'Last) - Digit) / 10 then return False; end if;
         Value := Value * 10 + Digit;
      end loop;
      return True;
   end Decimal;

   procedure Transfer (Table : in out IO.Handle_Table; Path : String; Offset : U64;
                       Data : in out Bytes; Writing, Trim : Boolean; Message : String) is
      Handle : IO.Handle;
      Count : Natural;
      Position : U64;
      Result, Closed : Status;
      Text : String (1 .. Data'Length);
   begin
      IO.Handles.Open (Table, State.Files, Path, (not Writing, Writing), Handle, Result);
      if Result = Success then
         IO.Streams.Seek (Table, State.Files, Handle, I64 (Offset), IO.Streams.Beginning, Position, Result);
         if Result = Success then
            if Writing then
               IO.Streams.Write (Table, State.Files, Handle, Data, Count, Result);
               if Result = Success and then Count /= Data'Length then Result := IO_Error; end if;
            else
               IO.Streams.Read (Table, State.Files, Handle, Data, Count, Result);
            end if;
         end if;
         IO.Handles.Close (Table, State.Files, Handle, Closed);
         if Result = Success then Result := Closed; end if;
      end if;
      if Result /= Success then HAL.Console.Line (Status'Image (Result));
      elsif Writing then HAL.Console.Line (Message);
      else
         for Index in 1 .. Count loop
            declare Value : constant U8 := Data (Data'First + Index - 1);
            begin Text (Index) := (if Value in 32 .. 126 then Character'Val (Value) else '?'); end;
         end loop;
         while Trim and then Count > 0 and then Text (Count) = ' ' loop Count := Count - 1; end loop;
         HAL.Console.Line (Text (1 .. Count));
      end if;
   end Transfer;

   procedure File_Command (Table : in out IO.Handle_Table; Arguments : String; Writing : Boolean) is
      Path_Last, Offset_Last : Natural;
      Offset, Count : U64;
   begin
      Path_Last := Arguments'First;
      while Path_Last <= Arguments'Last and then Arguments (Path_Last) /= ' ' loop
         Path_Last := Path_Last + 1;
      end loop;
      Offset_Last := Path_Last + 1;
      while Offset_Last <= Arguments'Last and then Arguments (Offset_Last) /= ' ' loop
         Offset_Last := Offset_Last + 1;
      end loop;
      if Path_Last = Arguments'First or else Offset_Last >= Arguments'Last or else
        not Decimal (Arguments (Path_Last + 1 .. Offset_Last - 1), Offset) then
         HAL.Console.Line (Help);
         return;
      end if;
      declare
         Path : String renames Arguments (Arguments'First .. Path_Last - 1);
         Payload : String renames Arguments (Offset_Last + 1 .. Arguments'Last);
         Data : Bytes (1 .. Slot_Size) := (others => 0);
      begin
         if Writing then
            if Payload'Length > Slot_Size then HAL.Console.Line ("text too long"); return; end if;
            for Index in 1 .. Payload'Length loop
               Data (Index) := Character'Pos (Payload (Payload'First + Index - 1));
            end loop;
            Transfer (Table, Path, Offset, Data (1 .. Payload'Length), True, False, "written");
         elsif Decimal (Payload, Count) and then Count in 1 .. Slot_Size then
            Transfer (Table, Path, Offset, Data (1 .. Natural (Count)), False, False, "");
         else HAL.Console.Line ("count must be 1..128"); end if;
      end;
   end File_Command;

   procedure Grow_Command (Arguments : String; Result : out Status) is
      Split : Natural := Arguments'First;
      Length : U64;
   begin
      while Split <= Arguments'Last and then Arguments (Split) /= ' ' loop Split := Split + 1; end loop;
      Result := Invalid_Argument;
      if Split = Arguments'First or else Split >= Arguments'Last or else
        not Decimal (Arguments (Split + 1 .. Arguments'Last), Length) then return; end if;
      Users.Edit_File (VFS.Mounts.Grow, Arguments (Arguments'First .. Split - 1), Length, Result);
   end Grow_Command;

   procedure Start is
   begin
      Table := (others => <>);
      HAL.Console.Line ("EXT data console: " & Help);
      HAL.Console.Put ("axiom> ");
      Active := True;
   end Start;

   procedure Poll is
      Data : Bytes (1 .. Slot_Size) := (others => 0);
      Result : Status;
   begin
      if not Active or else not Read_Line then return; end if;
      if not Valid then HAL.Console.Line ("line too long");
      elsif Line (1 .. Length) = "halt" then Active := False; return;
      elsif Line (1 .. Length) = "uname -a" then
         HAL.Console.Line ("AxiomOS " & Architecture.Name & " 0.1.0-dev AxiomOS");
      elsif Line (1 .. Length) = "show" then
         Transfer (Table, Slot_Path, 0, Data, False, True, "");
      elsif Length >= 5 and then Line (1 .. 5) = "save " then
         if Length > Slot_Size + 5 then HAL.Console.Line ("text too long");
         else
            Data := (others => Character'Pos (' '));
            for Index in 6 .. Length loop Data (Index - 5) := Character'Pos (Line (Index)); end loop;
            Transfer (Table, Slot_Path, 0, Data, True, False, "saved");
         end if;
      elsif Length > 5 and then Line (1 .. 5) = "read " then
         File_Command (Table, Line (6 .. Length), False);
      elsif Length > 6 and then Line (1 .. 6) = "write " then
         File_Command (Table, Line (7 .. Length), True);
      elsif Length > 7 and then Line (1 .. 7) = "create " then
         Users.Edit_File (VFS.Mounts.Create, Line (8 .. Length), 0, Result);
         HAL.Console.Line (Status'Image (Result));
      elsif Length > 5 and then Line (1 .. 5) = "grow " then
         Grow_Command (Line (6 .. Length), Result);
         HAL.Console.Line (Status'Image (Result));
      elsif Length > 7 and then Line (1 .. 7) = "remove " then
         Users.Edit_File (VFS.Mounts.Remove, Line (8 .. Length), 0, Result);
         HAL.Console.Line (Status'Image (Result));
      else HAL.Console.Line (Help);
      end if;
      Length := 0;
      Valid := True;
      HAL.Console.Put ("axiom> ");
   end Poll;

   procedure Run is
   begin
      Start;
      while Active loop
         Poll;
         HAL.CPU.Pause;
      end loop;
   end Run;
end AxiomOS.Kernel.Storage_Console;
