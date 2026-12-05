with Interfaces;
with AxiomOS.Storage.Checksums;
with AxiomOS.Storage.Endian; use AxiomOS.Storage.Endian;
package body AxiomOS.Storage.Ext is
   use type U8, U32, U64;
   subtype Inode_Data is Bytes (0 .. 255);
   procedure Inode (V : Volume; Id : U64; Data : out Inode_Data; Result : out Status;
                    Location : access U64 := null) is
      Desc : Bytes (0 .. 63);
      Group, Table, Index, Expected : U64;
      Full_Inode : Bytes (0 .. 4095);
      C : U32;
      Number : Bytes (0 .. 3);
   begin
      Data := (others => 0); Result := Corrupt;
      if Id = 0 or else Id > V.Inodes then return; end if;
      Group := (Id - 1) / V.Inodes_Per_Group;
      Index := (Id - 1) mod V.Inodes_Per_Group;
      Storage.Read (V.Disk, V.Descriptors + Group * V.Descriptor_Size,
                    Desc (0 .. Natural (V.Descriptor_Size) - 1), Result);
      if Result /= Success then return; end if;
      if V.Metadata_Checksum then
         for I in 0 .. 3 loop Number (I) := U8 ((Group / Interfaces.Shift_Left (U64 (1), 8 * I)) mod 256); end loop;
         C := Checksums.CRC32C (Number, V.Checksum_Seed);
         Expected := LE (Desc, 30, 2); Desc (30 .. 31) := (others => 0);
         C := Checksums.CRC32C (Desc (0 .. Natural (V.Descriptor_Size) - 1), C);
         if U64 (C and 16#FFFF#) /= Expected then Result := Corrupt; return; end if;
      end if;
      Table := LE (Desc, 8, 4);
      if V.Descriptor_Size = 64 then Table := Table + LE (Desc, 40, 4) * 2 ** 32; end if;
      if Table = 0 or else Table >= V.Blocks then Result := Corrupt; return; end if;
      if Location /= null then Location.all := Table * V.Block_Size + Index * V.Inode_Size; end if;
      Storage.Read (V.Disk, Table * V.Block_Size + Index * V.Inode_Size,
                    Full_Inode (0 .. Natural (V.Inode_Size) - 1), Result);
      if Result /= Success then return; end if;
      if V.Metadata_Checksum then
         for I in 0 .. 3 loop Number (I) := U8 ((Id / Interfaces.Shift_Left (U64 (1), 8 * I)) mod 256); end loop;
         C := Checksums.CRC32C (Number, V.Checksum_Seed);
         C := Checksums.CRC32C (Full_Inode (100 .. 103), C);
         Expected := LE (Full_Inode, 124, 2); Full_Inode (124 .. 125) := (others => 0);
         if V.Inode_Size > 128 and then LE (Full_Inode, 128, 2) >= 4 then
            Expected := Expected + LE (Full_Inode, 130, 2) * 65536;
            Full_Inode (130 .. 131) := (others => 0);
         end if;
         C := Checksums.CRC32C (Full_Inode (0 .. Natural (V.Inode_Size) - 1), C);
         if (V.Inode_Size > 128 and then LE (Full_Inode, 128, 2) >= 4 and then U64 (C) /= Expected) or else
           ((V.Inode_Size = 128 or else LE (Full_Inode, 128, 2) < 4) and then U64 (C and 16#FFFF#) /= Expected)
         then Result := Corrupt; return; end if;
      end if;
      Data (0 .. Natural (U64'Min (V.Inode_Size, 256)) - 1) :=
        Full_Inode (0 .. Natural (U64'Min (V.Inode_Size, 256)) - 1);
   end Inode;
   procedure Object (V : Volume; Id : U64; Item : out File_Object; Result : out Status) is
      Data : Inode_Data;
      Mode : U64;
   begin
      Item := (others => <>);
      Inode (V, Id, Data, Result);
      if Result /= Success then return; end if;
      Mode := LE (Data, 0, 2) and 16#F000#;
      if Mode /= 16#4000# and Mode /= 16#8000# then Result := Unsupported; return; end if;
      Item := (Id, LE (Data, 4, 4), Mode = 16#4000#);
      if Mode = 16#8000# then Item.Length := Item.Length + LE (Data, 108, 4) * 2 ** 32; end if;
   end Object;
   procedure Recover (V : Volume; Super : Bytes; Result : out Status);

   procedure Read_Super (V : in out Volume; Super : out Bytes; Result : out Status) is
      Incompat, Compat, RO, Log : U64;
   begin
      V.Kind := Unknown;
      Storage.Read (V.Disk, 1024, Super, Result);
      if Result /= Success then return; end if;
      Result := Corrupt;
      if LE (Super, 56, 2) /= 16#EF53# then return; end if;
      Log := LE (Super, 24, 4);
      if Log > 2 then Result := Unsupported; return; end if;
      V.Block_Size := 1024 * Interfaces.Shift_Left (U64 (1), Natural (Log));
      Incompat := LE (Super, 96, 4); Compat := LE (Super, 92, 4); RO := LE (Super, 100, 4);
      if (Incompat and not U64 (16#22C6#)) /= 0 or else
        (RO and not U64 (16#47B#)) /= 0 then Result := Unsupported; return; end if;
      V.Metadata_Checksum := (RO and 16#400#) /= 0;
      if V.Metadata_Checksum then
         if Super (373) /= 1 or else U64 (Checksums.CRC32C (Super (0 .. 1019))) /= LE (Super, 1020, 4)
         then Result := Corrupt; return; end if;
         V.Checksum_Seed := (if (Incompat and 16#2000#) /= 0 then U32 (LE (Super, 624, 4))
                            else Checksums.CRC32C (Super (104 .. 119)));
      end if;
      V.Features := Incompat; V.Blocks := LE (Super, 4, 4);
      V.Descriptor_Size := 32;
      if (Incompat and 16#80#) /= 0 then
         V.Blocks := V.Blocks + LE (Super, 336, 4) * 2 ** 32;
         V.Descriptor_Size := LE (Super, 254, 2);
         if V.Descriptor_Size /= 64 then Result := Unsupported; return; end if;
      end if;
      V.Inodes := LE (Super, 0, 4); V.Per_Group := LE (Super, 32, 4);
      V.Inodes_Per_Group := LE (Super, 40, 4);
      V.Inode_Size := (if LE (Super, 76, 4) = 0 then 128 else LE (Super, 88, 2));
      if V.Blocks = 0 or else V.Blocks > V.Disk.Length / V.Block_Size or else
        V.Inodes < 2 or else V.Per_Group = 0 or else V.Inodes_Per_Group = 0 or else
        V.Inode_Size < 128 or else V.Inode_Size > V.Block_Size or else
        V.Block_Size mod V.Inode_Size /= 0 then Result := Corrupt; return; end if;
      V.Descriptors := (if V.Block_Size = 1024 then 2048 else V.Block_Size);
      V.Kind := (if (Incompat and 16#40#) /= 0 then EXT4 elsif (Compat and 4) /= 0 then EXT3 else EXT2);
      Result := Success;
   end Read_Super;

   procedure Mount (V : in out Volume; Result : out Status; Allow_Data_Write : Boolean) is
      Super : Bytes (0 .. 1023);
      Root_Object : File_Object;
   begin
      V.Data_Write := False;
      V.Journal_Replayed := False;
      Read_Super (V, Super, Result);
      if Result /= Success then return; end if;
      if (V.Features and 4) /= 0 then
         Result := Unsupported;
         if Allow_Data_Write and then V.Disk.Write /= null and then V.Disk.Flush /= null and then
           (LE (Super, 92, 4) and 4) /= 0 and then LE (Super, 228, 4) = 0 and then
           LE (Super, 232, 4) = 0 and then (LE (Super, 58, 2) and 2) = 0
         then
            Recover (V, Super, Result);
            if Result = Success then
               Read_Super (V, Super, Result);
               if Result = Success and then (V.Features and 4) /= 0 then Result := Corrupt; end if;
               V.Journal_Replayed := Result = Success;
            end if;
         end if;
         if Result /= Success then V.Kind := Unknown; return; end if;
      end if;
      if (LE (Super, 58, 2) and 1) = 0 then V.Kind := Unknown; Result := Corrupt; return; end if;
      Object (V, 2, Root_Object, Result);
      V.Root := Root_Object;
      if Result = Success and then not V.Root.Directory then Result := Corrupt; end if;
      if Result /= Success then V.Kind := Unknown; end if;
      V.Data_Write := Result = Success and then Allow_Data_Write and then
        V.Disk.Write /= null and then V.Disk.Flush /= null and then
        LE (Super, 58, 2) = 1 and then LE (Super, 232, 4) = 0;
   end Mount;
   procedure Block (V : Volume; Data : Inode_Data; Id, Logical : U64;
                    Physical : out U64; Result : out Status;
                    Visit_Index : access procedure (Physical : U64) := null) is
      Tree : Bytes (0 .. 4095) := (others => 0);
      Entries, Depth, Maximum, Previous, Key, Child_Block, N, Span, Index, Ptr : U64;
      Pos : Natural;
      Word : Bytes (0 .. 3);
      C : U32;
      Check_Pos : Natural;
   begin
      Physical := 0; Result := Corrupt;
      if (LE (Data, 32, 4) and 16#80000#) /= 0 then
         Tree (0 .. 59) := Data (40 .. 99); Maximum := 60; Previous := 6;
         for Level in 0 .. 5 loop
            if LE (Tree, 0, 2) /= 16#F30A# then return; end if;
            Entries := LE (Tree, 2, 2); Depth := LE (Tree, 6, 2);
            if Depth >= Previous or else Depth > 5 or else Entries > (Maximum - 12) / 12 or else
              LE (Tree, 4, 2) > (Maximum - 12) / 12 or else Entries > LE (Tree, 4, 2) then return; end if;
            Child_Block := 0; Previous := Depth;
            for I in 0 .. Integer (Entries) - 1 loop
               Pos := 12 + I * 12; Key := LE (Tree, Pos, 4);
               if Depth = 0 then
                  N := LE (Tree, Pos + 4, 2);
                  Span := (if N > 32768 then N - 32768 else N);
                  if Span = 0 then return; end if;
                  if Logical >= Key and then Logical - Key < Span then
                     if N > 32768 then Result := Success; return; end if;
                     Physical := LE (Tree, Pos + 8, 4) + LE (Tree, Pos + 6, 2) * 2 ** 32 + Logical - Key;
                     if Physical >= V.Blocks or else Physical = 0 then return; end if;
                     Result := Success; return;
                  end if;
               elsif Key <= Logical then
                  Child_Block := LE (Tree, Pos + 4, 4) + LE (Tree, Pos + 8, 2) * 2 ** 32;
               end if;
            end loop;
            if Depth = 0 or Child_Block = 0 then Result := Success; return; end if;
            if Child_Block >= V.Blocks then return; end if;
            if Visit_Index /= null then Visit_Index (Child_Block); end if;
            Storage.Read (V.Disk, Child_Block * V.Block_Size, Tree (0 .. Natural (V.Block_Size) - 1), Result);
            if Result /= Success then return; end if;
            Result := Corrupt; Maximum := V.Block_Size;
            if V.Metadata_Checksum then
               for I in 0 .. 3 loop Word (I) := U8 ((Id / Interfaces.Shift_Left (U64 (1), 8 * I)) mod 256); end loop;
               C := Checksums.CRC32C (Word, V.Checksum_Seed);
               C := Checksums.CRC32C (Data (100 .. 103), C);
               Check_Pos := 12 + Natural (LE (Tree, 4, 2)) * 12;
               if Check_Pos > Natural (V.Block_Size) - 4 then return; end if;
               C := Checksums.CRC32C (Tree (0 .. Check_Pos - 1), C);
               if U64 (C) /= LE (Tree, Check_Pos, 4) then return; end if;
            end if;
         end loop;
      else
         if Logical < 12 then Physical := LE (Data, 40 + Natural (Logical) * 4, 4);
         else
            N := V.Block_Size / 4; Index := Logical - 12; Span := N;
            for Level in 1 .. 3 loop
               if Index < Span then
                  Ptr := LE (Data, 84 + Level * 4, 4);
                  for D in reverse 1 .. Level loop
                     if Ptr = 0 then Physical := 0; Result := Success; return; end if;
                     if Ptr >= V.Blocks then return; end if;
                     if Visit_Index /= null then Visit_Index (Ptr); end if;
                     Span := 1;
                     for J in 1 .. D - 1 loop Span := Span * N; end loop;
                     Storage.Read (V.Disk, Ptr * V.Block_Size + (Index / Span) * 4, Word, Result);
                     if Result /= Success then return; end if;
                     Ptr := LE (Word, 0, 4); Index := Index mod Span;
                  end loop;
                  Physical := Ptr; exit;
               end if;
               Index := Index - Span; Span := Span * N;
               if Level = 3 then Result := Unsupported; return; end if;
            end loop;
         end if;
         if Physical >= V.Blocks then Result := Corrupt; return; end if;
         Result := Success;
      end if;
   end Block;

   Journal_Magic : constant := 16#C03B3998#;
   Max_Journal_Blocks : constant := 4096;
   Max_Replay_Entries : constant := 1024;

   function BE (Data : Bytes; Offset, Count : Natural) return U64 is
      Value : U64 := 0;
   begin
      for Index in Offset .. Offset + Count - 1 loop
         Value := Value * 256 + U64 (Data (Index));
      end loop;
      return Value;
   end BE;

   procedure Put_BE (Data : in out Bytes; Offset, Count : Natural; Value : U64) is
      Rest : U64 := Value;
   begin
      for Index in reverse Offset .. Offset + Count - 1 loop
         Data (Index) := U8 (Rest mod 256);
         Rest := Rest / 256;
      end loop;
   end Put_BE;

   procedure Put_LE (Data : in out Bytes; Offset, Count : Natural; Value : U64) is
      Rest : U64 := Value;
   begin
      for Index in Offset .. Offset + Count - 1 loop
         Data (Data'First + Index) := U8 (Rest mod 256);
         Rest := Rest / 256;
      end loop;
   end Put_LE;

   type Edit_Kind is (Create_File, Grow_File, Remove_File);
   procedure Edit (V : in out Volume; Action : Edit_Kind; Parent : in out File_Object; Name : String;
                   Item : in out File_Object; Length : U64; Result : out Status) is separate;

   procedure Create (V : in out Volume; Parent : in out File_Object; Name : String; Result : out Status) is
      Item : File_Object;
   begin
      Edit (V, Create_File, Parent, Name, Item, 0, Result);
   end Create;

   procedure Grow (V : in out Volume; Item : in out File_Object; Length : U64; Result : out Status) is
      Parent : File_Object;
   begin
      Edit (V, Grow_File, Parent, "", Item, Length, Result);
   end Grow;

   procedure Remove (V : in out Volume; Parent : File_Object; Name : String; Result : out Status) is
      Item : File_Object;
      Directory : File_Object := Parent;
   begin
      Edit (V, Remove_File, Directory, Name, Item, 0, Result);
   end Remove;

   procedure Recover (V : Volume; Super : Bytes; Result : out Status) is
      Journal_Id : constant U64 := LE (Super, 224, 4);
      Size : constant Positive := Positive (V.Block_Size);
      Super_Block : constant U64 := 1024 / V.Block_Size;
      Super_Offset : constant Natural := 1024 mod Size;
      type Block_List is array (Natural range <>) of U64;
      File_Blocks : Block_List (0 .. Max_Journal_Blocks - 1);
      Index_Blocks : Block_List (1 .. 128);
      Index_Count : Natural := 0;
      Too_Many_Indexes : Boolean := False;
      Inode_Block, Descriptor_Block : U64;
      Inode_Offset : aliased U64;
      type Log_Entry is record
         Target : U64;
         Source : Natural;
         Transaction : U32;
         Revoked, Escaped : Boolean;
      end record;
      Log : array (1 .. Max_Replay_Entries) of Log_Entry;
      Count, Committed : Natural := 0;
      Journal_Super, Header, Payload : Bytes (0 .. Size - 1);
      Recovered_Super : Bytes (0 .. 1023);
      Journal_Inode : Inode_Data;
      Length, First, Cursor, Consumed, Tag_Size, Tail, Position, Revoke_Size : Natural;
      File_Length, Incompat, Target, Flags, Expected, Limit : U64;
      Sequence, Seed : U32;
      Checksummed, Wide, Have_UUID : Boolean;
      Last : Boolean;

      procedure Remember_Index (Physical : U64) is
      begin
         for Index in 1 .. Index_Count loop
            if Index_Blocks (Index) = Physical then return; end if;
         end loop;
         if Index_Count = Index_Blocks'Length then Too_Many_Indexes := True; return; end if;
         Index_Count := Index_Count + 1;
         Index_Blocks (Index_Count) := Physical;
      end Remember_Index;

      procedure Read_Log (Index : Natural; Data : out Bytes) is
      begin
         Storage.Read (V.Disk, File_Blocks (Index) * V.Block_Size, Data, Result);
      end Read_Log;

      procedure Advance is
      begin
         Consumed := Consumed + 1;
         Cursor := (if Cursor + 1 = Length then First else Cursor + 1);
      end Advance;

      function Safe_Target (Block_Number : U64) return Boolean is
      begin
         if Block_Number >= V.Blocks then return False; end if;
         for Index in 0 .. Length - 1 loop
            if File_Blocks (Index) = Block_Number then return False; end if;
         end loop;
         for Index in 1 .. Index_Count loop
            if Index_Blocks (Index) = Block_Number then return False; end if;
         end loop;
         return True;
      end Safe_Target;

      function Valid_Checksum (Data : in out Bytes; At_Byte : Natural) return Boolean is
         Stored : constant U64 := BE (Data, At_Byte, 4);
      begin
         Data (At_Byte .. At_Byte + 3) := (others => 0);
         return U64 (Checksums.CRC32C (Data, Seed)) = Stored;
      end Valid_Checksum;

      function Same_Layout (Candidate : Bytes; Recovery_Bit : Boolean) return Boolean is
        (Candidate (0 .. 3) = Super (0 .. 3) and then Candidate (4 .. 7) = Super (4 .. 7) and then
         Candidate (20 .. 43) = Super (20 .. 43) and then Candidate (56 .. 57) = Super (56 .. 57) and then
         (LE (Candidate, 58, 2) and 2) = 0 and then Candidate (76 .. 95) = Super (76 .. 95) and then
         (LE (Candidate, 96, 4) or (if Recovery_Bit then 4 else 0)) = V.Features and then
         Candidate (100 .. 119) = Super (100 .. 119) and then Candidate (208 .. 235) = Super (208 .. 235) and then
         Candidate (252 .. 255) = Super (252 .. 255) and then Candidate (268 .. 339) = Super (268 .. 339) and then
         Candidate (624 .. 627) = Super (624 .. 627));

      function Compatible (Block_Number : U64; Data : Bytes) return Boolean is
         Original : Bytes (0 .. Size - 1);
         Offset : Natural;
         Field : Natural;
      begin
         if Block_Number = Super_Block then
            declare Candidate : constant Bytes (0 .. 1023) := Data (Super_Offset .. Super_Offset + 1023);
            begin
               return Same_Layout (Candidate, True) and then (not V.Metadata_Checksum or else
                 U64 (Checksums.CRC32C (Candidate (0 .. 1019))) = LE (Candidate, 1020, 4));
            end;
         elsif Block_Number in Inode_Block | Descriptor_Block then
            Storage.Read (V.Disk, Block_Number * V.Block_Size, Original, Result);
            if Result /= Success then return False; end if;
            if Block_Number = Inode_Block then
               Offset := Natural (Inode_Offset mod V.Block_Size);
               return Data (Offset .. Offset + Natural (V.Inode_Size) - 1) =
                 Original (Offset .. Offset + Natural (V.Inode_Size) - 1);
            end if;
            Offset := Natural ((V.Descriptors + (Journal_Id - 1) / V.Inodes_Per_Group * V.Descriptor_Size) mod V.Block_Size);
            Field := Offset + 8;
            return Data (Field .. Field + 3) = Original (Field .. Field + 3) and then
              (V.Descriptor_Size = 32 or else Data (Offset + 40 .. Offset + 43) = Original (Offset + 40 .. Offset + 43));
         end if;
         return True;
      end Compatible;

      function Superseded (Index : Positive) return Boolean is
      begin
         for Later in Index + 1 .. Committed loop
            if Log (Later).Target = Log (Index).Target then return True; end if;
         end loop;
         for Earlier in reverse 1 .. Index - 1 loop
            exit when Log (Earlier).Transaction /= Log (Index).Transaction;
            if Log (Earlier).Target = Log (Index).Target and then Log (Earlier).Revoked then return True; end if;
         end loop;
         return False;
      end Superseded;

      procedure Scan_Record (Malformed : out Boolean) is
         Zero_UUID : constant Bytes (0 .. 15) := (others => 0);
      begin
         Malformed := True;
         Result := Corrupt;
         case BE (Header, 4, 4) is
            when 1 =>
               if Checksummed and then not Valid_Checksum (Header, Tail) then return; end if;
               Position := 12;
               Have_UUID := False;
               Last := False;
               while Position + Tag_Size <= Tail loop
                  Target := BE (Header, Position, 4);
                  Flags := (if Checksummed then BE (Header, Position + 4, 4) else BE (Header, Position + 6, 2));
                  if Wide then Target := Target + BE (Header, Position + 8, 4) * 2 ** 32; end if;
                  Expected := (if Checksummed then BE (Header, Position + 12, 4) else 0);
                  Position := Position + Tag_Size;
                  if (Flags and not U64 (11)) /= 0 or else not Safe_Target (Target) then return; end if;
                  if (Flags and 2) = 0 then
                     if Position + 16 > Tail or else
                       (Header (Position .. Position + 15) /= Journal_Super (48 .. 63) and then
                        Header (Position .. Position + 15) /= Zero_UUID)
                     then return; end if;
                     Have_UUID := True;
                     Position := Position + 16;
                  elsif not Have_UUID then return;
                  end if;
                  if Consumed = Length - First then return; end if;
                  if Count = Log'Length then Result := Unsupported; return; end if;
                  Malformed := False;
                  Read_Log (Cursor, Payload);
                  if Result /= Success then return; end if;
                  Malformed := True;
                  Result := Corrupt;
                  if Checksummed and then U64 (Checksums.CRC32C (Payload,
                    Checksums.CRC32C (Header (8 .. 11), Seed))) /= Expected then return; end if;
                  if (Flags and 1) /= 0 and then BE (Payload, 0, 4) /= 0 then return; end if;
                  Count := Count + 1;
                  Log (Count) := (Target, Cursor, Sequence, False, (Flags and 1) /= 0);
                  Advance;
                  Last := (Flags and 8) /= 0;
                  exit when Last;
               end loop;
               if not Last then return; end if;
            when 2 =>
               Malformed := False;
               if Checksummed and then not Valid_Checksum (Header, 16) then return; end if;
               Committed := Count;
               Sequence := Sequence + 1;
            when 5 =>
               if (Incompat and 1) = 0 or else (Checksummed and then not Valid_Checksum (Header, Tail)) then return; end if;
               Limit := BE (Header, 12, 4);
               if Limit not in 16 .. U64 (Tail) or else (Limit - 16) mod U64 (Revoke_Size) /= 0 then return; end if;
               Position := 16;
               while Position < Natural (Limit) loop
                  Target := BE (Header, Position, Revoke_Size);
                  if not Safe_Target (Target) then return; end if;
                  if Count = Log'Length then Result := Unsupported; return; end if;
                  Count := Count + 1;
                  Log (Count) := (Target, 0, Sequence, True, False);
                  Position := Position + Revoke_Size;
               end loop;
            when others => Result := Unsupported; return;
         end case;
         Malformed := False;
         Result := Success;
      end Scan_Record;

      function Commit_Ahead return Boolean is
      begin
         while Consumed < Length - First loop
            Read_Log (Cursor, Payload);
            if Result /= Success then return True; end if;
            if BE (Payload, 0, 4) = Journal_Magic and then BE (Payload, 4, 4) = 2 and then
              BE (Payload, 8, 4) = U64 (Sequence)
            then Result := Corrupt; return True; end if;
            Advance;
         end loop;
         return False;
      end Commit_Ahead;

      Malformed : Boolean;
   begin
      Result := Unsupported;
      if Journal_Id = 0 then return; end if;
      Inode (V, Journal_Id, Journal_Inode, Result, Inode_Offset'Access);
      if Result /= Success then return; end if;
      Inode_Block := Inode_Offset / V.Block_Size;
      Descriptor_Block := (V.Descriptors + (Journal_Id - 1) / V.Inodes_Per_Group * V.Descriptor_Size) / V.Block_Size;
      File_Length := LE (Journal_Inode, 4, 4) + LE (Journal_Inode, 108, 4) * 2 ** 32;
      Result := Unsupported;
      if (LE (Journal_Inode, 0, 2) and 16#F000#) /= 16#8000# or else
        File_Length mod V.Block_Size /= 0 or else File_Length / V.Block_Size not in 2 .. Max_Journal_Blocks
      then return; end if;
      for Index in 0 .. Natural (File_Length / V.Block_Size) - 1 loop
         Block (V, Journal_Inode, Journal_Id, U64 (Index), File_Blocks (Index), Result, Remember_Index'Access);
         if Result /= Success then return; end if;
         if File_Blocks (Index) = 0 or else File_Blocks (Index) = Super_Block or else
           File_Blocks (Index) in Inode_Block | Descriptor_Block then Result := Corrupt; return; end if;
         for Previous in 0 .. Index - 1 loop
            if File_Blocks (Index) = File_Blocks (Previous) then Result := Corrupt; return; end if;
         end loop;
      end loop;
      if Too_Many_Indexes then Result := Unsupported; return; end if;
      Read_Log (0, Journal_Super);
      if Result /= Success then return; end if;
      Result := Corrupt;
      Limit := BE (Journal_Super, 16, 4);
      if BE (Journal_Super, 0, 4) /= Journal_Magic or else BE (Journal_Super, 4, 4) /= 4 or else
        BE (Journal_Super, 12, 4) /= V.Block_Size or else Limit /= File_Length / V.Block_Size or else
        BE (Journal_Super, 20, 4) not in 1 .. Limit - 1 or else BE (Journal_Super, 28, 4) >= Limit or else
        BE (Journal_Super, 32, 4) /= 0 or else BE (Journal_Super, 64, 4) /= 1 or else
        Journal_Super (48 .. 63) /= Super (104 .. 119)
      then return; end if;
      Length := Natural (Limit);
      First := Natural (BE (Journal_Super, 20, 4));
      Cursor := Natural (BE (Journal_Super, 28, 4));
      Sequence := U32 (BE (Journal_Super, 24, 4));
      Incompat := BE (Journal_Super, 40, 4);
      Checksummed := (Incompat and 16#10#) /= 0;
      Wide := (Incompat and 2) /= 0;
      Result := Unsupported;
      if BE (Journal_Super, 36, 4) /= 0 or else BE (Journal_Super, 44, 4) /= 0 or else
        (Incompat and not U64 (16#13#)) /= 0 then return; end if;
      Seed := Checksums.CRC32C (Journal_Super (48 .. 63));
      if Checksummed then
         Expected := BE (Journal_Super, 252, 4);
         Journal_Super (252 .. 255) := (others => 0);
         if Journal_Super (80) /= 4 or else U64 (Checksums.CRC32C (Journal_Super (0 .. 1023))) /= Expected then
            Result := Corrupt; return;
         end if;
      end if;
      Tag_Size := (if Checksummed then 16 elsif Wide then 12 else 8);
      Tail := (if Checksummed then Size - 4 else Size);
      Revoke_Size := (if Wide then 8 else 4);
      Consumed := 0;
      if Cursor /= 0 and then Cursor < First then Result := Corrupt; return; end if;
      while Cursor /= 0 and then Consumed < Length - First loop
         Read_Log (Cursor, Header);
         if Result /= Success then return; end if;
         if BE (Header, 0, 4) /= Journal_Magic or else BE (Header, 8, 4) /= U64 (Sequence) then
            if Commit_Ahead then return; end if;
            exit;
         end if;
         Advance;
         Scan_Record (Malformed);
         if Result /= Success then
            if Result /= Corrupt or else not Malformed or else Commit_Ahead then return; end if;
            exit;
         end if;
         if Consumed = Length - First then Result := Corrupt; return; end if;
      end loop;

      for Pass in 1 .. 2 loop
         for Entry_No in 1 .. Committed loop
            if not Log (Entry_No).Revoked and then not Superseded (Entry_No) then
               Target := Log (Entry_No).Target;
               Read_Log (Log (Entry_No).Source, Payload);
               if Result /= Success then return; end if;
               if Log (Entry_No).Escaped then Put_BE (Payload, 0, 4, Journal_Magic); end if;
               if Pass = 1 then
                  if not Compatible (Target, Payload) then
                     if Result = Success then Result := Unsupported; end if;
                     return;
                  end if;
               else
                  if Target = Super_Block then
                     Put_LE (Payload, Super_Offset + 96, 4, V.Features);
                     if V.Metadata_Checksum then
                        Put_LE (Payload, Super_Offset + 1020, 4,
                                U64 (Checksums.CRC32C (Payload (Super_Offset .. Super_Offset + 1019))));
                     end if;
                  end if;
                  Storage.Write (V.Disk, Target * V.Block_Size, Payload, Result);
                  if Result /= Success then return; end if;
               end if;
            end if;
         end loop;
      end loop;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Put_BE (Journal_Super, 24, 4, U64 (Sequence));
      Put_BE (Journal_Super, 28, 4, 0);
      if Checksummed then Put_BE (Journal_Super, 252, 4, U64 (Checksums.CRC32C (Journal_Super (0 .. 1023)))); end if;
      Storage.Write (V.Disk, File_Blocks (0) * V.Block_Size, Journal_Super, Result);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Storage.Read (V.Disk, 1024, Recovered_Super, Result);
      if Result /= Success then return; end if;
      if not Same_Layout (Recovered_Super, False) then Result := Corrupt; return; end if;
      Put_LE (Recovered_Super, 58, 2, LE (Recovered_Super, 58, 2) or 1);
      Put_LE (Recovered_Super, 96, 4, V.Features and not U64 (4));
      if V.Metadata_Checksum then
         Put_LE (Recovered_Super, 1020, 4, U64 (Checksums.CRC32C (Recovered_Super (0 .. 1019))));
      end if;
      Storage.Write (V.Disk, 1024, Recovered_Super, Result);
      if Result = Success then V.Disk.Flush (Result); end if;
   end Recover;

   procedure Read_File (V : Volume; Item : File_Object; Offset : U64;
                        Buffer : out Bytes; Count : out Natural; Result : out Status) is
      Data : Inode_Data;
      P, Cursor : U64 := Offset;
      Amount, Goal : Natural;
      Whole : Bytes (0 .. 4095);
      C : U32;
      Number : Bytes (0 .. 3);
   begin
      Count := 0; Buffer := (others => 0); Result := Success;
      if V.Write_Fault then Result := IO_Error; return; end if;
      if Offset >= Item.Length or Buffer'Length = 0 then return; end if;
      Goal := Natural (U64'Min (U64 (Buffer'Length), Item.Length - Offset));
      Inode (V, Item.Id, Data, Result);
      if Result /= Success then return; end if;
      if Item.Directory and then (LE (Data, 32, 4) and 16#1000#) /= 0 then
         Result := Unsupported; return;
      end if;
      while Count < Goal loop
         Block (V, Data, Item.Id, Cursor / V.Block_Size, P, Result);
         if Result /= Success then return; end if;
         Amount := Natural'Min (Goal - Count, Natural (V.Block_Size - Cursor mod V.Block_Size));
         if P /= 0 then
            if Item.Directory and V.Metadata_Checksum then
               Storage.Read (V.Disk, P * V.Block_Size, Whole (0 .. Natural (V.Block_Size) - 1), Result);
               if Result /= Success then return; end if;
               declare Tail : constant Natural := Natural (V.Block_Size) - 12;
               begin
                  if LE (Whole, Tail, 4) /= 0 or else LE (Whole, Tail + 4, 2) /= 12 or else
                    LE (Whole, Tail + 6, 2) /= 16#DE00# then Result := Corrupt; return; end if;
                  for I in 0 .. 3 loop Number (I) := U8 ((Item.Id / Interfaces.Shift_Left (U64 (1), 8 * I)) mod 256); end loop;
                  C := Checksums.CRC32C (Number, V.Checksum_Seed);
                  C := Checksums.CRC32C (Data (100 .. 103), C);
                  C := Checksums.CRC32C (Whole (0 .. Tail - 1), C);
                  if U64 (C) /= LE (Whole, Tail + 8, 4) then Result := Corrupt; return; end if;
               end;
               Buffer (Buffer'First + Count .. Buffer'First + Count + Amount - 1) :=
                 Whole (Natural (Cursor mod V.Block_Size) .. Natural (Cursor mod V.Block_Size) + Amount - 1);
            else
               Storage.Read (V.Disk, P * V.Block_Size + Cursor mod V.Block_Size,
                 Buffer (Buffer'First + Count .. Buffer'First + Count + Amount - 1), Result);
               if Result /= Success then return; end if;
            end if;
         elsif Item.Directory then Result := Corrupt; return;
         end if;
         Count := Count + Amount; Cursor := Cursor + U64 (Amount);
      end loop;
   end Read_File;
   procedure Map_Spans (V : Volume; Data : Inode_Data; Id, Offset : U64;
                        Length : Natural; Allow_Holes : Boolean;
                        Plan : out Transfer_Plan; Result : out Status) is
      Cursor : U64 := Offset;
      Remaining : U64 := U64 (Length);
      Physical, Relative, Amount : U64;
      Mapped : Transfer_Plan;
   begin
      Plan := (others => <>);
      Result := Invalid_Argument;
      if Length > Max_Planned_Transfer or else not Fits (V.Disk.Base, V.Disk.Length) then return; end if;
      Result := Success;
      while Remaining /= 0 loop
         Block (V, Data, Id, Cursor / V.Block_Size, Physical, Result);
         if Result /= Success then return; end if;
         if Physical = 0 and then not Allow_Holes then Result := Unsupported; return; end if;
         Amount := U64'Min (Remaining, V.Block_Size - Cursor mod V.Block_Size);
         Relative := (if Physical = 0 then 0 else Physical * V.Block_Size + Cursor mod V.Block_Size);
         if Mapped.Count = Mapped.Spans'Length or else Relative > V.Disk.Length or else
           Amount > V.Disk.Length - Relative then Result := Corrupt; return; end if;
         Mapped.Count := Mapped.Count + 1;
         Mapped.Spans (Mapped.Count) := (V.Disk.Base + Relative, Natural (Amount), Physical = 0);
         Cursor := Cursor + Amount;
         Remaining := Remaining - Amount;
      end loop;
      Plan := Mapped;
   end Map_Spans;

   procedure Plan_Read (V : Volume; Item : File_Object; Offset : U64;
                        Length : Natural; Plan : out Transfer_Plan; Result : out Status) is
      Data : Inode_Data;
   begin
      Plan := (others => <>);
      Result := Invalid_Argument;
      if V.Write_Fault then Result := IO_Error; return; end if;
      if Item.Directory or else Length > Max_Planned_Transfer or else
        V.Kind not in EXT2 | EXT3 | EXT4 or else not Fits (V.Disk.Base, V.Disk.Length)
      then return; end if;
      Result := Success;
      if Length = 0 or else Offset >= Item.Length then return; end if;
      Inode (V, Item.Id, Data, Result);
      if Result = Success then
         Map_Spans (V, Data, Item.Id, Offset, Natural (U64'Min (U64 (Length), Item.Length - Offset)),
                    True, Plan, Result);
      end if;
   end Plan_Read;

   procedure Check_Write (V : Volume; Item : File_Object; Offset, Length : U64;
                          Data : out Inode_Data; Result : out Status) is
      File_Length : U64;
   begin
      Result := Permission_Denied;
      if V.Write_Fault then Result := IO_Error; return; end if;
      if not V.Data_Write or else Item.Directory then return; end if;
      Result := Unsupported;
      if V.Kind not in EXT2 | EXT3 | EXT4 then return; end if;
      Inode (V, Item.Id, Data, Result);
      if Result /= Success then return; end if;
      Result := Permission_Denied;
      if (LE (Data, 0, 2) and 16#F002#) /= 16#8002# or else LE (Data, 26, 2) = 0 or else
        (LE (Data, 32, 4) and not U64 (16#80000#)) /= 0 then return; end if;
      File_Length := LE (Data, 4, 4) + LE (Data, 108, 4) * 2 ** 32;
      Result := Invalid_Argument;
      if Offset > File_Length or else Length > File_Length - Offset then return; end if;
      Result := Success;
   end Check_Write;

   procedure Plan_Write (V : Volume; Item : File_Object; Offset : U64;
                         Length : Natural; Plan : out Transfer_Plan; Result : out Status) is
      Data : Inode_Data;
   begin
      Plan := (others => <>);
      Check_Write (V, Item, Offset, U64 (Length), Data, Result);
      if Result = Success then Map_Spans (V, Data, Item.Id, Offset, Length, False, Plan, Result); end if;
   end Plan_Write;

   procedure Write_File (V : Volume; Item : File_Object; Offset : U64;
                         Buffer : Bytes; Count : out Natural; Result : out Status) is
      Data : Inode_Data;
      Physical, Cursor : U64;
      Done, Amount : Natural;
   begin
      Count := 0;
      Check_Write (V, Item, Offset, U64 (Buffer'Length), Data, Result);
      if Result /= Success then return; end if;
      for Preflight in reverse Boolean loop
         Cursor := Offset; Done := 0;
         while Done < Buffer'Length loop
            Block (V, Data, Item.Id, Cursor / V.Block_Size, Physical, Result);
            if Result /= Success then return; end if;
            if Physical = 0 then Result := Unsupported; return; end if;
            Amount := Natural'Min (Buffer'Length - Done, Natural (V.Block_Size - Cursor mod V.Block_Size));
            if not Preflight then
               Storage.Write (V.Disk, Physical * V.Block_Size + Cursor mod V.Block_Size,
                 Buffer (Buffer'First + Done .. Buffer'First + Done + Amount - 1), Result);
               if Result /= Success then return; end if;
            end if;
            Done := Done + Amount; Cursor := Cursor + U64 (Amount);
         end loop;
      end loop;
      Result := Success;
      if Buffer'Length /= 0 then V.Disk.Flush (Result); end if;
      if Result = Success then Count := Buffer'Length; end if;
   end Write_File;
   procedure Child (V : Volume; Parent : File_Object; Name : String;
                    Item : out File_Object; Result : out Status) is
      Header : Bytes (0 .. 7); Text : Bytes (0 .. 254);
      Offset : U64 := 0;
      Id, Length, Name_Length : U64;
      Count : Natural;
   begin
      Item := (others => <>); Result := Invalid_Argument;
      if not Parent.Directory or Name'Length = 0 or Name'Length > 255 then return; end if;
      if Parent.Length > 64 * 1024 * 1024 then Result := Unsupported; return; end if;
      while Offset < Parent.Length loop
         Read_File (V, Parent, Offset, Header, Count, Result);
         if Result /= Success then return; end if;
         if Count /= 8 then Result := Corrupt; return; end if;
         Id := LE (Header, 0, 4); Length := LE (Header, 4, 2); Name_Length := LE (Header, 6, 1);
         if Length < 8 or else Length mod 4 /= 0 or else Length > V.Block_Size - Offset mod V.Block_Size or else
           Length > Parent.Length - Offset or else Name_Length > Length - 8 then Result := Corrupt; return; end if;
         if Id /= 0 and Name_Length = U64 (Name'Length) then
            Read_File (V, Parent, Offset + 8, Text (0 .. Name'Length - 1), Count, Result);
            if Result /= Success then return; end if;
            if Count = Name'Length and then Endian.Text (Text, 0, Name) then
               Object (V, Id, Item, Result); return;
            end if;
         end if;
         Offset := Offset + Length;
      end loop;
      Result := Not_Found;
   end Child;
end AxiomOS.Storage.Ext;
