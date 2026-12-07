with System.Storage_Elements;
with Sysapi;
with Interfaces;
package body User_Init is
   use Sysapi;
   use type Word;
   use type Interfaces.Unsigned_8;
   function Pointer (A : System.Address) return Word is
     (Word (System.Storage_Elements.To_Integer (A)));
   Thread_Path : aliased constant String := "/etc/motd";
   Thread_Count : Word := 0 with Atomic;
   Thread_At_Lock : Boolean := False with Atomic;
   Wait_Child : constant Word := 2 ** 31 + 10;
   Orphan_Parent : constant Word := 2 ** 31 + 11;
   Orphan_Live : constant Word := 2 ** 31 + 12;
   Orphan_Exited : constant Word := 2 ** 31 + 13;
   Payload_Byte : aliased constant String := "!";
   procedure Finish (Code : Word) with No_Return;
   procedure Finish (Code : Word) is
      Reply : constant Word := Call (0, Code, 0, 0);
      pragma Unreferenced (Reply);
   begin
      loop null; end loop;
   end Finish;

   function Wait_Or_Release (Child : Word) return Word is
      Reply : constant Word := Call (6, Child, 0, 0);
   begin
      if Reply = Wait_Child then return 1; end if;
      if Reply = 0 - 7 and then Call (9, Child, Pointer (Payload_Byte'Address), 1) = 1 then return 2; end if;
      return 3;
   end Wait_Or_Release;

   procedure Wait_Worker (Child : Word) with Convention => C;
   procedure Wait_Worker (Child : Word) is
   begin
      Finish (Wait_Or_Release (Child));
   end Wait_Worker;

   procedure Thread_Worker (Argument : Word) with Convention => C;
   procedure Thread_Worker (Argument : Word) is
      Buffer : aliased String (1 .. 16) with Volatile;
      File : Word;
      Duplicate : Word;
      Count : Word;
      Moved : Word;
      Base : constant Word := 16#10_0000_0000#;
      Cross_Page : constant Word := Base + 4090;
      Copied : String (1 .. 16) with Import, Volatile,
        Address => System.Storage_Elements.To_Address (16#10_0000_0FFA#);
      Stack_Cell : Word with Import, Volatile,
        Address => System.Storage_Elements.To_Address (16#806000#);
   begin
      if Stack_Cell /= 0 then Finish (60); end if;
      Stack_Cell := Argument;
      if Argument = 92 then Thread_At_Lock := True; end if;
      if Call (17, 1, 0, 0) /= 0 then Finish (61); end if;
      Thread_Count := Thread_Count + 1;
      if Call (18, 1, 0, 0) /= 0 then Finish (62); end if;
      Moved := Call (24, 1, 0, 0);
      if Moved /= 1 and then Moved /= 0 - 2 then Finish (63); end if;
      File := Call (3, Pointer (Thread_Path'Address), Thread_Path'Length, 1);
      if File >= 2 ** 63 then Finish (64); end if;
      Count := Call (1, File, Pointer (Buffer'Address), Buffer'Length);
      if Count not in 7 .. Buffer'Length or else Call (15, File, 0, 0) < Count then Finish (65); end if;
      Duplicate := Call (16, File, 1, 0);
      if Duplicate >= 2 ** 63 or else Call (14, File, 0, 0) /= 0 or else
        Call (14, Duplicate, 0, 1) /= Count or else Call (4, Duplicate, 0, 0) /= 0 or else
        Call (7, Base, 8192, 11) /= Base or else Call (1, File, Cross_Page, Buffer'Length) /= Count then Finish (65); end if;
      for Index in 1 .. Natural (Count) loop
         if Copied (Index) /= Buffer (Index) then Finish (75); end if;
      end loop;
      if Call (13, Base + 4096, 4096, 1) /= 0 or else Call (1, File, Cross_Page, Buffer'Length) /= 0 - 6 or else
        Call (14, File, 0, 1) /= Count or else Call (8, Base, 8192, 0) /= 0 or else
        Call (1, File, Cross_Page, Buffer'Length) /= 0 - 6 or else Call (14, File, 0, 1) /= Count or else
        Call (4, File, 0, 0) /= 0 then Finish (76); end if;
      if Argument = 91 and then Call (17, 2, 0, 0) /= 0 then Finish (62); end if;
      Finish (Argument);
   end Thread_Worker;

   procedure Main (Argument : Word) is
      Message : aliased constant String := "AXIOM:USER:ADA:HELLO" & Character'Val (10);
      Path : aliased constant String := "/etc/motd";
      Buffer : aliased String (1 .. 64) with Volatile;
      Handle, Count, Ignore : Word;
      Base : constant Word := 16#10_0000_0000#;
      Mapping_Size : constant Word := 2 * 1024 * 1024;
      type Data is array (Natural range 0 .. 12287) of Interfaces.Unsigned_8;
      Pages : Data with Import, Volatile,
        Address => System.Storage_Elements.To_Address (16#10_0000_0000#);
      Far_Byte : Interfaces.Unsigned_8 with Import, Volatile,
        Address => System.Storage_Elements.To_Address (16#10_003F_FFFF#);
      Clock : Word;
      Data_Path : aliased constant String := "/tmp/user-data";
      Payload : aliased constant String := "Ada file I/O";
      Copy_Handle : Word;
      Passed : aliased constant String := "AXIOM:USER:MEMORY:PASS" & Character'Val (10);
      Demand_Passed : aliased constant String := "AXIOM:USER:DEMAND:PASS" & Character'Val (10);
      Ranges_Passed : aliased constant String := "AXIOM:USER:MAP-RANGES:PASS" & Character'Val (10);
      Files_Passed : aliased constant String := "AXIOM:USER:FILES:PASS" & Character'Val (10);
      Init_Path : aliased constant String := "/bin/init";
      Missing_Path : aliased constant String := "/bin/missing-job";
      Process_Passed : aliased constant String := "AXIOM:USER:SPAWN-IPC:PASS" & Character'Val (10);
      Parcel : aliased String (1 .. 9) with Volatile;
      function Parcel_Sender return Word is
         Sender : Word := 0;
      begin
         for Index in reverse 1 .. 8 loop
            Sender := 256 * Sender + Word (Character'Pos (Parcel (Index)));
         end loop;
         return Sender;
      end Parcel_Sender;
      Child : Word;
      Thread_Passed : aliased constant String := "AXIOM:SCHED:RESIDENT-THREADS:PASS" & Character'Val (10);
      Worker_Entry : constant Word := Pointer (Thread_Worker'Address);
      procedure Exit_With (Code : Word) with No_Return;
      procedure Exit_With (Code : Word) is
         R : Word;
      begin
         R := Call (0, Code, 0, 0);
         loop null; end loop;
      end Exit_With;
      procedure Check_Owner_Fault is
      begin
         if Call (7, Base, 8192, 11) /= Base then Exit_With (70); end if;
         if Pages (0) /= 0 then Exit_With (71); end if;
         Pages (4096) := 42;
         if Pages (4096) /= 42 or else Pages (0) /= 0 then Exit_With (72); end if;
         if Call (8, Base, 8192, 0) /= 0 then Exit_With (74); end if;
      end Check_Owner_Fault;
      procedure Check_Processes is
      begin
         if Call (5, 16#100000#, 16, 0) /= 0 - 6 or else
           Call (5, Pointer (Path'Address), Path'Length, 0) /= 0 - 13 then Exit_With (53); end if;
         Child := Call (5, Pointer (Init_Path'Address), Init_Path'Length, 73);
         if Child = 0 or else Child >= 2 ** 63 or else Call (6, Child, 0, 0) /= 73 then Exit_With (54); end if;
         if Call (10, Pointer (Parcel'Address), 8, 0) /= 0 - 2 or else
           Call (10, 16#100000#, 9, 0) /= 0 - 6 or else
           Call (10, Pointer (Parcel'Address), 9, 0) /= 9 or else Parcel (9) /= '!' then Exit_With (55); end if;
         if Parcel_Sender /= Child then Exit_With (56); end if;
         if Call (5, Pointer (Path'Address), Path'Length, 0) /= 0 - 13 or else
           Call (6, Child, 0, 0) /= 0 - 10 then Exit_With (53); end if;
         if Call (6, Child, 0, 0) /= 0 - 10 or else Call (10, Pointer (Parcel'Address), 9, 0) /= 0 - 8 or else
           Call (9, Child, Pointer (Payload_Byte'Address), 1) /= 0 - 10 then Exit_With (57); end if;
         Ignore := Call (2, 257, Pointer (Process_Passed'Address), Process_Passed'Length);
      end Check_Processes;
      procedure Yield_For (Duration : Word);

      procedure Check_Threads is
         First, Reused, Peer, Moved : Word;
         Started : Word;
      begin
         if Call (19, 16#100000#, 0, 0) /= 0 - 6 then Exit_With (66); end if;
         First := Call (19, Worker_Entry, 91, 0);
         if First /= 2 or else Call (17, 1, 0, 0) /= 0 or else Call (18, 1, 0, 0) /= 0 or else
           Call (20, First, 0, 0) /= 91 or else Call (17, 2, 0, 0) /= 0 or else
           Call (18, 2, 0, 0) /= 0 or else Call (20, 1, 0, 0) /= 0 - 2 then Exit_With (67); end if;
         Moved := Call (24, 1, 0, 0);
         if Moved /= 1 and then Moved /= 0 - 2 then Exit_With (77); end if;
         if Call (18, 1, 0, 0) /= 0 - 6 or else Call (17, 1, 0, 0) /= 0 or else
           Call (17, 1, 0, 0) /= 0 - 2 then Exit_With (68); end if;
         Reused := Call (19, Worker_Entry, 92, 0);
         if Reused /= 258 then Exit_With (68); end if;
         Started := Call (11, 0, 0, 0);
         while not Thread_At_Lock loop
            if Call (12, 0, 0, 0) /= 0 or else Call (11, 0, 0, 0) - Started > 5_000_000 then Exit_With (68); end if;
         end loop;
         Yield_For (50_000);
         if Call (18, 1, 0, 0) /= 0 then Exit_With (68); end if;
         if Call (24, 0, 0, 0) /= 0 then Exit_With (78); end if;
         if Call (20, First, 0, 0) /= 0 - 4 or else
           Call (20, Reused, 0, 0) /= 92 or else Thread_Count /= 2 then Exit_With (68); end if;
         Peer := Call (5, Pointer (Init_Path'Address), Init_Path'Length, 2 ** 31 + 3);
         if Peer = 0 or else Peer >= 2 ** 63 or else Call (20, Reused, 0, 0) /= 0 - 4 or else
           Call (6, Peer, 0, 0) /= 93 then Exit_With (69); end if;
         Ignore := Call (2, 257, Pointer (Thread_Passed'Address), Thread_Passed'Length);
      end Check_Threads;
      procedure Yield_For (Duration : Word) is
         Start : constant Word := Call (11, 0, 0, 0);
      begin
         while Call (11, 0, 0, 0) - Start < Duration loop
            if Call (12, 0, 0, 0) /= 0 then Exit_With (80); end if;
         end loop;
      end Yield_For;
      function Spawn (Mode : Word) return Word is
         Id : constant Word := Call (5, Pointer (Init_Path'Address), Init_Path'Length, Mode);
      begin
         if Id = 0 or else Id >= 2 ** 63 then Exit_With (81); end if;
         return Id;
      end Spawn;
      procedure Check_Owner_Protocol is
         Worker, Outcome, Joined : Word;
      begin
         Child := Spawn (Wait_Child);
         if Call (6, 255, 0, 0) /= 0 - 10 or else Call (9, Child, 16#100000#, 1) /= 0 - 6 then
            Exit_With (82);
         end if;
         Worker := Call (19, Pointer (Wait_Worker'Address), Child, 0);
         if Worker = 0 or else Worker >= 2 ** 63 then Exit_With (83); end if;
         Outcome := Wait_Or_Release (Child);
         Joined := Call (20, Worker, 0, 0);
         if Outcome not in 1 .. 2 or else Joined /= 3 - Outcome or else Call (6, Child, 0, 0) /= 0 - 10 then
            Exit_With (84);
         end if;
         Child := Spawn (Orphan_Exited);
         Yield_For (1_000_000);
         if Call (6, Child, 0, 0) /= Orphan_Exited then Exit_With (85); end if;
         Child := Spawn (Orphan_Parent);
         if Call (6, Child, 0, 0) /= Orphan_Parent then Exit_With (85); end if;
      end Check_Owner_Protocol;
   begin
      if Argument = 2 ** 31 then
         Check_Owner_Fault;
         Check_Processes;
         Check_Threads;
         Check_Owner_Protocol;
         if Call (5, Pointer (Missing_Path'Address), Missing_Path'Length, 0) /= 0 - 4 then Exit_With (79); end if;
         Exit_With (0);
      elsif Argument in 2 ** 31 + 1 .. 2 ** 31 + 2 then
         if Call (12, 0, 0, 0) /= 0 then Exit_With (58); end if;
         Exit_With (Argument);
      elsif Argument = 2 ** 31 + 3 then
         if Call (19, Worker_Entry, 94, 0) /= 2 then Exit_With (59); end if;
         Exit_With (93);
      elsif Argument in 2 ** 31 + 4 .. 2 ** 31 + 9 then
         Clock := Call (11, 0, 0, 0);
         while Call (11, 0, 0, 0) - Clock < 300_000 loop
            if Call (12, 0, 0, 0) /= 0 then Exit_With (58); end if;
         end loop;
         Exit_With (Argument);
      elsif Argument = Wait_Child then
         loop
            Count := Call (10, Pointer (Parcel'Address), Parcel'Length, 0);
            exit when Count /= 0 - 8;
            if Call (12, 0, 0, 0) /= 0 then Exit_With (86); end if;
         end loop;
         if Count /= 9 or else Parcel (9) /= '!' or else Call (6, Parcel_Sender, 0, 0) /= 0 - 6 then
            Exit_With (87);
         end if;
         Exit_With (Argument);
      elsif Argument = Orphan_Parent then
         Child := Spawn (Orphan_Exited);
         Yield_For (100_000);
         Child := Spawn (Orphan_Live);
         Exit_With (Argument);
      elsif Argument = Orphan_Exited or else Argument = Orphan_Live then
         if Argument = Orphan_Live then Yield_For (500_000); end if;
         Exit_With (Argument);
      elsif Argument /= 0 then
         if Argument = 73 then Check_Owner_Fault; end if;
         if Call (9, 0, Pointer (Payload_Byte'Address), 1) /= 1 then Exit_With (51); end if;
         if Call (9, 0, Pointer (Payload_Byte'Address), 1) /= 0 - 8 then Exit_With (52); end if;
         Exit_With (Argument);
      end if;
      Count := Call (2, 257, Pointer (Message'Address), Message'Length);
      if Count /= Message'Length then Exit_With (10); end if;
      -- A supervisor address must be rejected before copying any bytes.
      Count := Call (2, 257, 16#100000#, 16);
      if Count < 2 ** 63 then Exit_With (11); end if;
      if Call (21, Pointer (Path'Address), Path'Length, 0) /= 0 - 6 then Exit_With (14); end if;
      Handle := Call (3, Pointer (Path'Address), Path'Length, 1);
      if Handle >= 2 ** 63 then Exit_With (12); end if;
      Count := Call (1, Handle, Pointer (Buffer'Address), Buffer'Length);
      if Count = 0 or else Count > Buffer'Length then Exit_With (13); end if;
      Ignore := Call (2, 257, Pointer (Buffer'Address), Count);
      Ignore := Call (4, Handle, 0, 0);
      Clock := Call (11, 0, 0, 0);
      if Call (7, Base, 4096, 3) /= Base or else
        Call (7, Base + 4096, 4096, 3) /= Base + 4096 then Exit_With (20); end if;
      for I in 0 .. 8191 loop
         if Pages (I) /= 0 then Exit_With (21); end if;
      end loop;
      if Call (7, Base, 4096, 3) < 2 ** 63 or else
        Call (7, Base + 8192, 4096, 7) < 2 ** 63 or else
        Call (7, Base + 1, 4096, 3) < 2 ** 63 then Exit_With (22); end if;
      Handle := Call (3, Pointer (Path'Address), Path'Length, 1);
      Count := Call (1, Handle, Base + 4090, 64);
      if Count = 0 or else Count > 64 then Exit_With (23); end if;
      if Call (2, 257, Base + 4090, Count) /= Count then Exit_With (24); end if;
      -- Whole-range validation must reject this read before advancing the file.
      if Call (13, Base + 4096, 4096, 1) /= 0 then Exit_With (25); end if;
      if Call (1, Handle, Base + 4090, 64) < 2 ** 63 then Exit_With (26); end if;
      if Call (13, Base + 4096, 4096, 3) /= 0 then Exit_With (27); end if;
      Ignore := Call (4, Handle, 0, 0);
      Pages (0) := 99;
      if Call (8, Base, 4096, 0) /= 0 or else Call (8, Base, 4096, 0) < 2 ** 63 then Exit_With (28); end if;
      if Call (7, Base, 4096, 3) /= Base or else Pages (0) /= 0 then Exit_With (29); end if;
      if Call (8, Base, 4096, 0) /= 0 or else Call (8, Base + 4096, 4096, 0) /= 0 then Exit_With (30); end if;
      if Call (11, 0, 0, 0) < Clock then Exit_With (31); end if;
      Ignore := Call (2, 257, Pointer (Passed'Address), Passed'Length);
      if Call (12, 0, 0, 0) /= 0 or else Call (7, Base, 8192, 11) /= Base then Exit_With (32); end if;
      if Pages (0) /= 0 then Exit_With (33); end if;
      Pages (4090) := 77;
      Handle := Call (3, Pointer (Path'Address), Path'Length, 1);
      Count := Call (1, Handle, Base + 4090, 64);
      if Count not in 7 .. 64 or else Pages (4090) = 77 or else Pages (4096) = 0 then Exit_With (34); end if;
      if Call (4, Handle, 0, 0) /= 0 or else Call (8, Base, 8192, 0) /= 0 then Exit_With (35); end if;
      if Call (7, Base, 8192, 11) /= Base then Exit_With (36); end if;
      Pages (4096) := 64;
      if Pages (4096) /= 64 or else Call (13, Base, 8192, 1) /= 0 or else Pages (0) /= 0 or else
        Call (7, Base + 8192, 4096, 9) /= Base + 8192 then Exit_With (37); end if;
      Ignore := Call (2, 257, Pointer (Demand_Passed'Address), Demand_Passed'Length);
      if Call (8, Base, 3 * 4096, 0) /= 0 or else Call (7, Base, 3 * 4096, 11) /= Base then Exit_With (70); end if;
      Pages (0) := 71;
      if Call (13, Base + 4096, 4096, 1) /= 0 or else Pages (4096) /= 0 then Exit_With (71); end if;
      if Pages (8192) /= 0 then Exit_With (72); end if;
      Pages (8192) := 73;
      if Pages (4096) /= 0 or else Pages (0) /= 71 then Exit_With (73); end if;
      Handle := Call (3, Pointer (Path'Address), Path'Length, 1);
      if Handle >= 2 ** 63 or else Call (1, Handle, Base + 4090, 64) /= 0 - 6 or else
        Call (8, Base + 4096, 4096, 0) /= 0 or else Call (13, Base, 3 * 4096, 1) /= 0 - 4 or else
        Call (1, Handle, Base + 4090, 64) /= 0 - 6 or else
        Call (8, Base, 3 * 4096, 0) /= 0 - 4 or else Pages (0) /= 71 or else Pages (8192) /= 73
      then Exit_With (74); end if;
      if Call (7, Base + 4096, 4096, 3) /= Base + 4096 or else Pages (4096) /= 0 or else
        Call (13, Base, 3 * 4096, 3) /= 0 or else Call (1, Handle, Base + 4090, 64) not in 7 .. 64 or else
        Call (4, Handle, 0, 0) /= 0 or else Call (8, Base, 3 * 4096, 0) /= 0
      then Exit_With (75); end if;
      if Call (7, Base, Mapping_Size + 4096, 11) /= 0 - 2 or else
        Call (7, Base, Mapping_Size, 11) /= Base or else
        Call (7, Base + Mapping_Size, Mapping_Size, 11) /= Base + Mapping_Size or else Far_Byte /= 0
      then Exit_With (76); end if;
      Pages (0) := 1;
      Far_Byte := 2;
      if Call (13, Base, 2 * Mapping_Size, 1) /= 0 or else Pages (0) /= 1 or else Far_Byte /= 2 or else
        Call (8, Base, 2 * Mapping_Size, 0) /= 0 or else
        Call (7, Base + 2 * Mapping_Size - 4096, 4096, 11) /= Base + 2 * Mapping_Size - 4096 or else
        Far_Byte /= 0 or else Call (8, Base + 2 * Mapping_Size - 4096, 4096, 0) /= 0
      then Exit_With (77); end if;
      Ignore := Call (2, 257, Pointer (Ranges_Passed'Address), Ranges_Passed'Length);
      Handle := Call (3, Pointer (Data_Path'Address), Data_Path'Length, 3);
      if Handle >= 2 ** 63 then Exit_With (40); end if;
      if Call (2, Handle, Pointer (Payload'Address), Payload'Length) /= Payload'Length or else
        Call (15, Handle, 0, 0) /= Payload'Length then Exit_With (41); end if;
      -- Signed -3 relative to EOF, followed by a read-only, independent cursor.
      if Call (14, Handle, Word'Last - 2, 2) /= Payload'Length - 3 then Exit_With (42); end if;
      Copy_Handle := Call (16, Handle, 1, 0);
      if Copy_Handle >= 2 ** 63 then Exit_With (43); end if;
      if Call (2, Copy_Handle, Pointer (Payload'Address), 1) < 2 ** 63 or else
        Call (16, Copy_Handle, 3, 0) < 2 ** 63 then Exit_With (44); end if;
      if Call (1, Copy_Handle, Pointer (Buffer'Address), 3) /= 3 then Exit_With (45); end if;
      for I in 1 .. 3 loop
         if Buffer (I) /= Payload (Payload'Length - 3 + I) then Exit_With (45); end if;
      end loop;
      if Call (14, Handle, 0, 1) /= Payload'Length - 3 then Exit_With (46); end if;
      if Call (4, Copy_Handle, 0, 0) /= 0 or else
        Call (15, Copy_Handle, 0, 0) < 2 ** 63 then Exit_With (47); end if;
      if Call (14, Handle, 0, 0) /= 0 or else
        Call (1, Handle, Pointer (Buffer'Address), Payload'Length) /= Payload'Length then Exit_With (48); end if;
      for I in Payload'Range loop
         if Buffer (I) /= Payload (I) then Exit_With (48); end if;
      end loop;
      Ignore := Call (2, 257, Pointer (Files_Passed'Address), Files_Passed'Length);
      Check_Processes;
      -- Deliberately leave Handle open: Exit_Process must drop the mount lease.
      Exit_With (0);
   end Main;
end User_Init;
