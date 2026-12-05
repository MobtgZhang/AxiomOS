with Ada.Command_Line;
with Ada.Streams; use Ada.Streams;
with Ada.Streams.Stream_IO;
with Ada.Text_IO;
with AxiomOS.IO.Handles;
with AxiomOS.Storage.Checksums;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.VFS.Mounts;
procedure Ext_Transaction_Tests is
   use type U8, U32, U64;
   package SIO renames Ada.Streams.Stream_IO;
   package Mounts renames AxiomOS.VFS.Mounts;
   package Handles renames AxiomOS.IO.Handles;
   Base_File, Output : SIO.File_Type;
   type Image_Access is access Stream_Element_Array;
   Durable, Cached, Baseline, Dirty : Image_Access;
   Last : Stream_Element_Offset;
   Steps, Flushes, Fail_At, First_Checkpoint : Natural := 0;
   Result : Status;
   FS : AxiomOS.VFS.File_System;
   Node : AxiomOS.VFS.Node_Id;
   Table : AxiomOS.IO.Handle_Table;
   Handle : AxiomOS.IO.Handle;
   Data : Bytes (0 .. 16);
   Marker : constant Bytes := (16#A5#, 16#39#, 16#F0#);
   Count : Natural;
   Cross_Group : constant Boolean := Ada.Command_Line.Argument_Count = 3 and then Ada.Command_Line.Argument (3) = "--cross-group";
   Path : constant String := (if Cross_Group then "/transaction-test" else "/etc/transaction-test");
   Grow_Length : constant U64 := (if Ada.Command_Line.Argument_Count >= 8 then 32 * Page_Size else 8193);
   type Operation is (Create, Grow, Remove);

   procedure Require (Condition : Boolean; Message : String) is
   begin
      if not Condition then
         raise Program_Error with Message & ": " & Status'Image (Result) & " step" & Natural'Image (Fail_At);
      end if;
   end Require;

   procedure Disk_Read (Offset : U64; Buffer : out Bytes; Status_Code : out Status) is
      Start : constant Stream_Element_Offset := Stream_Element_Offset (Offset);
   begin
      for Index in Buffer'Range loop Buffer (Index) := U8 (Cached (Start + Stream_Element_Offset (Index - Buffer'First))); end loop;
      Status_Code := Success;
   end Disk_Read;

   procedure Disk_Write (Offset : U64; Buffer : Bytes; Status_Code : out Status) is
      Start : constant Stream_Element_Offset := Stream_Element_Offset (Offset);
   begin
      Steps := Steps + 1;
      Status_Code := IO_Error;
      if Steps = Fail_At then return; end if;
      for Index in Buffer'Range loop Cached (Start + Stream_Element_Offset (Index - Buffer'First)) := Stream_Element (Buffer (Index)); end loop;
      Status_Code := Success;
   end Disk_Write;

   procedure Flush (Status_Code : out Status) is
   begin
      Steps := Steps + 1;
      Status_Code := IO_Error;
      if Steps = Fail_At then return; end if;
      Flushes := Flushes + 1;
      if Flushes = 4 then First_Checkpoint := Steps + 1; end if;
      Durable.all := Cached.all;
      Status_Code := Success;
   end Flush;

   procedure Mount (Writable : Boolean := True) is
   begin
      Mounts.Mount_Root (FS, (Disk_Read'Unrestricted_Access, 0, U64 (Cached'Length),
                         Disk_Write'Unrestricted_Access, Flush'Unrestricted_Access), Result, Writable);
   end Mount;

   procedure Save (Suffix : String);
   procedure Verify_Log_Content is
      Expected : constant String := Ada.Command_Line.Argument (4);
   begin
      Mount;
      Require (Result = Success and then FS.Root_Volume.Journal_Replayed, "mount dirty debugfs fixture");
      Mounts.Lookup (FS, "/etc/revoke-probe", Node, Result);
      Require (Result = Success, "locate replay data");
      Mounts.Read (FS, Node, 0, Data, Count, Result);
      Require (Result = Success and then Count = Expected'Length, "read replay data");
      for Index in Expected'Range loop
         Require (Data (Index - Expected'First) = U8 (Character'Pos (Expected (Index))), "compare replay data");
      end loop;
      Save ("");
   end Verify_Log_Content;

   procedure Apply (Action : Operation) is
   begin
      case Action is
         when Create => Mounts.Create_File (FS, Path, Result);
         when Grow => Mounts.Grow_File (FS, Path, Grow_Length, Result);
         when Remove => Mounts.Remove_File (FS, Path, Result);
      end case;
   end Apply;

   procedure Verify (Action : Operation; Committed : Boolean) is
   begin
      Mounts.Lookup (FS, Path, Node, Result);
      if (Action = Create and then not Committed) or else (Action = Remove and then Committed) then
         Require (Result = Not_Found, "file must be absent");
      else
         Require (Result = Success, "file must exist");
         if (Action = Grow and then Committed) or else Action = Remove then
            Require (U64 (FS.Nodes (Node).Length) = Grow_Length, "grown inode has correct length");
            Mounts.Read (FS, Node, 4083, Data, Count, Result);
            Require (Result = Success and then Count = Data'Length and then
                     (for all Value of Data => Value = 0), "new file data is zero across block boundary");
            if Grow_Length > 8193 then
               Mounts.Read (FS, Node, Grow_Length - U64 (Data'Length), Data, Count, Result);
               Require (Result = Success and then Count = Data'Length and then
                        (for all Value of Data => Value = 0), "last allocated extent block is zero");
            end if;
            if Action = Remove then
               Mounts.Read (FS, Node, 8190, Data (0 .. Marker'Last), Count, Result);
               Require (Result = Success and then Count = Marker'Length and then
                        Data (0 .. Marker'Last) = Marker, "removal rollback preserves data across extents");
            end if;
         else Require (FS.Nodes (Node).Length = 0, "empty inode has correct length"); end if;
      end if;
   end Verify;

   procedure Save (Suffix : String) is
   begin
      SIO.Create (Output, SIO.Out_File, Ada.Command_Line.Argument (2) & Suffix & ".img");
      SIO.Write (Output, Durable.all);
      SIO.Close (Output);
   end Save;

   procedure Verify_Replay_Cuts (Action : Operation) is
      Boundary : Natural;
   begin
      Dirty.all := Durable.all;
      Cached.all := Dirty.all;
      Steps := 0; Flushes := 0; Fail_At := 0;
      Mount;
      Require (Result = Success and then FS.Root_Volume.Journal_Replayed, "committed log needs replay");
      Boundary := Steps;
      for Cut in 1 .. Boundary loop
         Cached.all := Dirty.all;
         Durable.all := Dirty.all;
         Steps := 0; Flushes := 0; Fail_At := Cut;
         Mount;
         Require (Result = IO_Error and then Steps = Cut, "device error interrupts replay");
         Cached.all := Durable.all;
         Fail_At := 0;
         Mount;
         Require (Result = Success, "mount after interrupted replay");
         Verify (Action, Committed => True);
         Cached.all := Durable.all;
         Mount;
         Require (Result = Success and then not FS.Root_Volume.Journal_Replayed,
                  "restarted replay leaves a clean volume");
      end loop;
      Durable.all := Dirty.all;
      Ada.Text_IO.Put_Line (Operation'Image (Action) & ": verified" & Natural'Image (Boundary) & " replay cuts");
   end Verify_Replay_Cuts;

   procedure Verify_Protected_Log is
      Size : constant Stream_Element_Offset := 4096;
      function Mapped (Argument : Positive) return Stream_Element_Offset is
        (Stream_Element_Offset'Value (Ada.Command_Line.Argument (Argument)) * Size);
      type Blocks is array (Positive range <>) of Stream_Element_Offset;
      Super : constant Stream_Element_Offset := Mapped (3);
      Ring_End : constant Stream_Element_Offset := Mapped (4);
      Descriptor : constant Stream_Element_Offset := Mapped (5);
      Payload : constant Stream_Element_Offset := Mapped (6);
      Commit : Stream_Element_Offset := 0;
      Next_Mapping : Positive := 7;
      Magic : constant Stream_Element_Array := (16#C0#, 16#3B#, 16#39#, 16#98#);
      Header : Bytes (0 .. 1023);
      CRC : U32;
   begin
      while Next_Mapping <= Ada.Command_Line.Argument_Count loop
         declare
            Start : constant Stream_Element_Offset := Mapped (Next_Mapping);
         begin
            if Dirty (Start .. Start + 3) = Magic and then Dirty (Start + 4 .. Start + 7) = (0, 0, 0, 2)
              and then Dirty (Start + 8 .. Start + 11) = Dirty (Descriptor + 8 .. Descriptor + 11)
            then
               Commit := Start;
               exit;
            end if;
         end;
         Next_Mapping := Next_Mapping + 1;
      end loop;
      Require (Commit /= 0 and then Next_Mapping < Ada.Command_Line.Argument_Count,
               "locate authenticated commit block and terminator");
      for Block of Blocks'(Descriptor, Payload, Commit) loop
         Cached.all := Dirty.all;
         Cached (Block + 128) := Cached (Block + 128) xor 1;
         Steps := 0; Fail_At := 0;
         Mount;
         Require (Result = Corrupt and then Steps = 0, "bad journal checksum must not write to disk");
      end loop;
      Ada.Text_IO.Put_Line ("CRC32C: rejected corrupt descriptor, payload and commit");

      Cached.all := Dirty.all;
      Cached (Ring_End .. Ring_End + Size - 1) := Dirty (Descriptor .. Descriptor + Size - 1);
      for Argument in 5 .. Next_Mapping loop
         Cached (Mapped (Argument) .. Mapped (Argument) + Size - 1) :=
           Dirty (Mapped (Argument + 1) .. Mapped (Argument + 1) + Size - 1);
      end loop;
      for Index in Header'Range loop Header (Index) := U8 (Cached (Super + Stream_Element_Offset (Index))); end loop;
      for Index in reverse 16 .. 19 loop
         if Header (Index) /= 0 then Header (Index) := Header (Index) - 1; exit; end if;
         Header (Index) := U8'Last;
      end loop;
      Header (28 .. 31) := Header (16 .. 19);
      for Index in 16 .. 19 loop Header (Index) := U8 (Dirty (Super + Stream_Element_Offset (Index))); end loop;
      Header (252 .. 255) := (others => 0);
      CRC := AxiomOS.Storage.Checksums.CRC32C (Header);
      for Index in reverse 252 .. 255 loop
         Header (Index) := U8 (CRC mod 256);
         CRC := CRC / 256;
      end loop;
      for Index in Header'Range loop Cached (Super + Stream_Element_Offset (Index)) := Stream_Element (Header (Index)); end loop;
      Mount;
      Require (Result = Success and then FS.Root_Volume.Journal_Replayed, "replay wraps at end of ring");
      Verify (Create, Committed => True);
      Durable.all := Dirty.all;
      Ada.Text_IO.Put_Line ("CRC32C: replayed committed transaction across ring boundary");
   end Verify_Protected_Log;

   procedure Verify_Fragmented_Extents is
      Before : Natural;
   begin
      Mount;
      Require (Result = Success, "mount fragmented extent fixture");
      Apply (Create);
      Require (Result = Success, "create fragmented extent target");
      for Fragment in 1 .. 4 loop
         declare
            Gap : constant String := "/etc/gap" & Character'Val (Character'Pos ('0') + Fragment);
            Offset : constant U64 := U64 (Fragment - 1) * Page_Size;
         begin
            Mounts.Grow_File (FS, Path, Offset + Page_Size, Result);
            Require (Result = Success, "append fragment");
            Mounts.Lookup (FS, Path, Node, Result);
            Require (Result = Success, "locate fragmented file");
            Mounts.Write (FS, Node, Offset, Marker, Count, Result);
            Require (Result = Success and then Count = Marker'Length, "write new fragment");
            Mounts.Create_File (FS, Gap, Result);
            Require (Result = Success, "create extent separator");
            Mounts.Grow_File (FS, Gap, Page_Size, Result);
            Require (Result = Success, "allocate extent separator");
         end;
      end loop;
      Before := Steps;
      Mounts.Grow_File (FS, Path, 5 * Page_Size, Result);
      Require (Result = No_Space and then Steps = Before and then not FS.Root_Volume.Write_Fault,
               "fifth extent rejected without disk writes");
      Mount;
      Require (Result = Success, "remount fragmented extent target");
      Mounts.Lookup (FS, Path, Node, Result);
      Require (Result = Success and then FS.Nodes (Node).Length = Natural (4 * Page_Size),
               "fragmented size remains unchanged");
      for Fragment in 0 .. 3 loop
         Mounts.Read (FS, Node, U64 (Fragment) * Page_Size, Data (0 .. Marker'Last), Count, Result);
         Require (Result = Success and then Count = Marker'Length and then Data (0 .. Marker'Last) = Marker,
                  "fragment survives remount");
      end loop;
      Save ("FRAGMENTED");
      Apply (Remove);
      Require (Result = Success, "free all four fragmented extents");
      Save ("FRAGMENTED-REMOVED");
      Ada.Text_IO.Put_Line ("EXT4: verified four extents and rollback at extent capacity");
   end Verify_Fragmented_Extents;

   procedure Verify_Directory_Growth is
      Directory_Path : constant String := "/dense";
      New_Path : constant String := Directory_Path & "/" & String'(1 .. 112 => 'x');
      Existing_Path : constant String := Directory_Path & "/" & String'(1 .. 111 => '0') & "1";
      Directory : AxiomOS.VFS.Node_Id;
      Write_Cuts, Replay_Cuts : Natural;

      procedure Verify_State (New_Entry : Boolean) is
      begin
         Mounts.Lookup (FS, Directory_Path, Directory, Result);
         Require (Result = Success and then FS.Nodes (Directory).Length =
                  (if New_Entry then 8192 else 4096), "directory size follows commit");
         Mounts.Lookup (FS, Existing_Path, Node, Result);
         Require (Result = Success, "existing directory entry preserved");
         Mounts.Lookup (FS, New_Path, Node, Result);
         Require (Result = (if New_Entry then Success else Not_Found), "new directory entry follows commit");
      end Verify_State;
   begin
      Mount;
      Require (Result = Success, "mount dense directory baseline");
      Verify_State (False);
      Steps := 0; Flushes := 0;
      Mounts.Create_File (FS, New_Path, Result);
      Require (Result = Success and then Flushes = 7, "directory growth transaction");
      Write_Cuts := Steps;
      Verify_State (True);
      Save ("DIR-GROW");
      for Cut in 1 .. Write_Cuts loop
         Cached.all := Baseline.all; Durable.all := Baseline.all;
         Fail_At := 0;
         Mount;
         Require (Result = Success, "mount before directory write cut");
         Steps := 0; Flushes := 0; Fail_At := Cut;
         Mounts.Create_File (FS, New_Path, Result);
         Require (Result = IO_Error and then FS.Root_Volume.Write_Fault, "directory write cut faults mount");
         declare
            Committed : constant Boolean := Flushes >= 4;
         begin
            if Flushes = 4 and then Cut = First_Checkpoint then
               Dirty.all := Durable.all;
               Save ("DIR-GROW-dirty");
            end if;
            Fail_At := 0;
            Cached.all := Durable.all;
            Mount;
            Require (Result = Success, "mount after directory write cut");
            Verify_State (Committed);
         end;
      end loop;
      Cached.all := Dirty.all; Durable.all := Dirty.all;
      Steps := 0; Flushes := 0;
      Mount;
      Require (Result = Success and then FS.Root_Volume.Journal_Replayed, "replay expanded directory");
      Replay_Cuts := Steps;
      for Cut in 1 .. Replay_Cuts loop
         Cached.all := Dirty.all; Durable.all := Dirty.all;
         Steps := 0; Flushes := 0; Fail_At := Cut;
         Mount;
         Require (Result = IO_Error and then Steps = Cut, "directory replay cut");
         Fail_At := 0;
         Cached.all := Durable.all;
         Mount;
         Require (Result = Success, "restart directory replay");
         Verify_State (True);
      end loop;
      Mounts.Remove_File (FS, New_Path, Result);
      Require (Result = Success, "remove entry in new directory block");
      Mounts.Create_File (FS, New_Path, Result);
      Require (Result = Success, "reuse new directory block without another expansion");
      Verify_State (True);
      Ada.Text_IO.Put_Line ("DIR-GROW: verified" & Natural'Image (Write_Cuts) & " write/flush and" &
                           Natural'Image (Replay_Cuts) & " replay cuts");
   end Verify_Directory_Growth;

   Boundary : Natural;
   Committed : Boolean;
begin
   SIO.Open (Base_File, SIO.In_File, Ada.Command_Line.Argument (1));
   Last := Stream_Element_Offset (SIO.Size (Base_File)) - 1;
   Durable := new Stream_Element_Array (0 .. Last);
   Cached := new Stream_Element_Array (0 .. Last);
   Baseline := new Stream_Element_Array (0 .. Last);
   Dirty := new Stream_Element_Array (0 .. Last);
   SIO.Read (Base_File, Baseline.all, Last);
   SIO.Close (Base_File);
   Require (Last = Baseline'Last, "read fixture");
   Cached.all := Baseline.all;
   Durable.all := Baseline.all;
   if Ada.Command_Line.Argument_Count = 4 and then Ada.Command_Line.Argument (3) = "--replay" then
      Verify_Log_Content;
      return;
   end if;
   Mount (Writable => False);
   Require (Result = Success, "mount readonly");
   Apply (Create);
   Require (Result = Permission_Denied and then Steps = 0, "readonly cannot create");
   for Action in Operation loop
      Mount;
      Require (Result = Success, "mount baseline");
      Steps := 0; Flushes := 0;
      Apply (Action);
      Require (Result = Success and then Flushes = 7, "commit and checkpoint");
      Verify (Action, Committed => True);
      Boundary := Steps;
      Save (Operation'Image (Action));
      for Cut in 1 .. Boundary loop
         Durable.all := Baseline.all;
         Cached.all := Baseline.all;
         Fail_At := 0;
         Mount;
         Require (Result = Success, "mount before cut");
         Steps := 0; Flushes := 0; Fail_At := Cut;
         Apply (Action);
         Require (Result = IO_Error and then FS.Root_Volume.Write_Fault, "device error faults mount");
         Apply (Action);
         Require (Result = IO_Error and then Steps = Cut, "faulted mount disallows additional mutations");
         Committed := Flushes >= 4;
         if Flushes = 4 and then Cut = First_Checkpoint then
            Save (Operation'Image (Action) & "-dirty");
            Verify_Replay_Cuts (Action);
            if Action = Create and then Ada.Command_Line.Argument_Count >= 8 then Verify_Protected_Log; end if;
            Flushes := 4;
         end if;
         Cached.all := Durable.all;
         Fail_At := 0;
         if Flushes in 2 .. 6 then
            Mount (Writable => False);
            Require (Result = Unsupported, "dirty volume must not mount read only");
         end if;
         Mount;
         Require (Result = Success, "mount after cut");
         Verify (Action, Committed);
         Cached.all := Durable.all;
         Mount;
         Require (Result = Success and then not FS.Root_Volume.Journal_Replayed, "second mount is clean");
         Verify (Action, Committed);
      end loop;
      Cached.all := Baseline.all;
      Durable.all := Baseline.all;
      Mount;
      Require (Result = Success, "mount for next stage");
      Apply (Action);
      Require (Result = Success, "write baseline for next stage");
      if Action = Grow then
         if Grow_Length > 8193 then
            Mounts.Grow_File (FS, Path, Grow_Length + 1, Result);
            Require (Result = Unsupported and then not FS.Root_Volume.Write_Fault, "reject growth beyond extent cap");
         end if;
         Mounts.Lookup (FS, Path, Node, Result);
         Require (Result = Success, "locate grown file");
         Mounts.Write (FS, Node, 8190, Marker, Count, Result);
         Require (Result = Success and then Count = Marker'Length, "write grown file across block boundary");
      end if;
      Baseline.all := Durable.all;
      if Action /= Remove then
         Handles.Open (Table, FS, Path, (True, False), Handle, Result);
         Require (Result = Success, "open lease");
         Mounts.Remove_File (FS, Path, Result);
         Require (Result = Busy, "open file cannot be removed");
         Mounts.Grow_File (FS, Path, 12288, Result);
         Require (Result = Busy, "open file cannot grow");
         Handles.Close (Table, FS, Handle, Result);
         Require (Result = Success, "close lease");
      end if;
      Ada.Text_IO.Put_Line (Operation'Image (Action) & ": verified" & Natural'Image (Boundary) & " write/flush cuts");
   end loop;
   if Ada.Command_Line.Argument_Count >= 8 then Verify_Fragmented_Extents; end if;
   if not Cross_Group then Verify_Directory_Growth; end if;
end Ext_Transaction_Tests;
