separate (AxiomOS.Storage.Ext)
procedure Edit (V : in out Volume; Action : Edit_Kind; Parent : in out File_Object; Name : String;
                Item : in out File_Object; Length : U64; Result : out Status) is
   Size : constant := 4096;
   Direct_Blocks : constant := 12;
   Extent_Blocks : constant := 32;
   Extent_Flag : constant := 16#80000#;
   Extent_Magic : constant := 16#F30A#;
   Extent_Slots : constant := 4;
   Max_Active_Groups : constant := 4;
   Max_Images : constant := 4 + 2 * Max_Active_Groups + Extent_Blocks;
   Fallback_Deletion_Time : constant := 946_684_800;
   subtype Image is Bytes (0 .. Size - 1);
   subtype Image_Id is Natural range 0 .. Max_Images;
   type Image_Entry is record
      Address : U64;
      Data : Image;
   end record;
   Images : array (Positive range 1 .. Max_Images) of Image_Entry;
   Used : Image_Id := 0;
   Super : Bytes (0 .. 1023);
   Descriptor_Table : Image renames Images (2).Data;
   Old_Inode, Journal_Inode : Inode_Data;
   Offset : aliased U64;
   Id, First_Inode, Journal_Id, Reserved_GDT, Group_Count : U64;
   Free_Blocks, Free_Inodes : U64;
   Sparse_Super : Boolean;
   type Group_State is record
      First, Stop, Data_First, Table, Table_End : U64 := 0;
      Block_Map, Inode_Map : Image_Id := 0;
      Blocks_Free, Inodes_Free : U64 := 0;
   end record;
   type Group_Array is array (U64 range 0 .. U64 (Size / 32) - 1) of Group_State;
   Groups : Group_Array;
   Loaded_Groups : Natural := 0;
   Inode_Group, Inode_Index : U64;
   Inode_Image, Data_Image : Image_Id;
   Dir_Image : Image_Id := 0;
   Directory_Grew : Boolean := False;
   Inode_Pos, Dir_Pos, Insert_Size, Previous, Add_At, Wanted : Natural := 0;
   type Block_Map is array (Natural range 0 .. Extent_Blocks - 1) of U64;
   File_Blocks : Block_Map := (others => 0);
   Blocks_Before, Blocks_After : Natural;
   Old_Length, Physical : U64;
   Use_Extents : Boolean := False;

   function Max_File_Length return U64 is
     ((if Use_Extents then Extent_Blocks else Direct_Blocks) * Size);

   function Load (Address : U64; Zero : Boolean := False) return Image_Id is
   begin
      for Index in 1 .. Used loop
         if Images (Index).Address = Address then
            if Zero then Result := Corrupt; return 0; end if;
            return Index;
         end if;
      end loop;
      if Used = Images'Length then Result := No_Space; return 0; end if;
      if Address >= V.Blocks then Result := Corrupt; return 0; end if;
      Used := Used + 1;
      Images (Used).Address := Address;
      if Zero then
         Images (Used).Data := (others => 0);
         Result := Success;
      else Storage.Read (V.Disk, Address * Size, Images (Used).Data, Result); end if;
      return (if Result = Success then Used else 0);
   end Load;

   function Bit (Map : Image; Index : U64) return Boolean is
     ((Map (Natural (Index / 8)) and Interfaces.Shift_Left (U8 (1), Natural (Index mod 8))) /= 0);

   procedure Set_Bit (Map : in out Image; Index : U64; Value : Boolean) is
      Byte : U8 renames Map (Natural (Index / 8));
      Mask : constant U8 := Interfaces.Shift_Left (U8 (1), Natural (Index mod 8));
   begin
      Byte := (if Value then Byte or Mask else Byte and not Mask);
   end Set_Bit;

   function First_Free (Map : Image; First, Limit : U64) return U64 is
   begin
      for Index in First .. Limit - 1 loop
         if not Bit (Map, Index) then return Index; end if;
      end loop;
      return Limit;
   end First_Free;

   function Descriptor_Offset (Number : U64) return Natural is (Natural (Number * V.Descriptor_Size));

   function Power_Of (Number, Base : U64) return Boolean is
      Value : U64 := Number;
   begin
      while Value > 1 and then Value mod Base = 0 loop Value := Value / Base; end loop;
      return Value = 1;
   end Power_Of;

   function Has_Super (Number : U64) return Boolean is
     (not Sparse_Super or else Number <= 1 or else Power_Of (Number, 3) or else
      Power_Of (Number, 5) or else Power_Of (Number, 7));

   procedure Bitmap_Checksums (Number : U64; Check : Boolean);

   procedure Load_Group (Number : U64) is
      Group : Group_State renames Groups (Number);
      Position : constant Natural := Descriptor_Offset (Number);
      Desc : Bytes renames Descriptor_Table (Position .. Position + Natural (V.Descriptor_Size) - 1);
      Bitmap_Block, Bitmap_Inode : U64;
      Descriptor_Copy : Bytes := Desc;
      Encoded : Bytes (0 .. 3);
   begin
      Result := Success;
      if Group.Block_Map /= 0 then return; end if;
      Result := Unsupported;
      if (LE (Desc, 18, 2) and not U64 (4)) /= 0 then return; end if;
      if V.Descriptor_Size = 64 and then LE (Desc, 32, 4) + LE (Desc, 36, 4) +
        LE (Desc, 40, 4) + LE (Desc, 44, 4) + LE (Desc, 48, 4) /= 0 then return; end if;
      Result := No_Space;
      if Loaded_Groups = Max_Active_Groups then return; end if;
      Result := Corrupt;
      if V.Metadata_Checksum then
         Put_LE (Encoded, 0, 4, Number);
         Put_LE (Descriptor_Copy, 30, 2, 0);
         if U64 (Checksums.CRC32C (Descriptor_Copy, Checksums.CRC32C (Encoded, V.Checksum_Seed))) mod 65536 /=
           LE (Desc, 30, 2) then return; end if;
      end if;
      Group.First := Number * V.Per_Group;
      Group.Stop := U64'Min (Group.First + V.Per_Group, V.Blocks);
      Group.Data_First := Group.First + (if Has_Super (Number) then 2 + Reserved_GDT else 0);
      Bitmap_Block := LE (Desc, 0, 4);
      Bitmap_Inode := LE (Desc, 4, 4);
      Group.Table := LE (Desc, 8, 4);
      Group.Table_End := Group.Table + (V.Inodes_Per_Group * V.Inode_Size + Size - 1) / Size;
      if Group.Data_First >= Group.Stop or else Group.Table < Group.Data_First or else Group.Table_End > Group.Stop or else
        Bitmap_Block not in Group.Data_First .. Group.Stop - 1 or else Bitmap_Inode not in Group.Data_First .. Group.Stop - 1 or else
        Bitmap_Block = Bitmap_Inode or else Bitmap_Block in Group.Table .. Group.Table_End - 1 or else
        Bitmap_Inode in Group.Table .. Group.Table_End - 1 then return; end if;
      Group.Blocks_Free := LE (Desc, 12, 2);
      Group.Inodes_Free := LE (Desc, 14, 2);
      if Group.Blocks_Free > Group.Stop - Group.First or else Group.Inodes_Free > V.Inodes_Per_Group then return; end if;
      Group.Block_Map := Load (Bitmap_Block);
      if Result /= Success then return; end if;
      Group.Inode_Map := Load (Bitmap_Inode);
      if Result /= Success then return; end if;
      if V.Metadata_Checksum then Bitmap_Checksums (Number, True); end if;
      if Result = Success then Loaded_Groups := Loaded_Groups + 1; end if;
   end Load_Group;

   function Data_Block (Group : Group_State; Address : U64) return Boolean is
     (Address >= Group.Data_First and then Address < Group.Stop and then
      Address not in Images (Group.Block_Map).Address | Images (Group.Inode_Map).Address and then
      Address not in Group.Table .. Group.Table_End - 1);

   procedure Verify_Block (Address : U64) is
      Number : constant U64 := Address / V.Per_Group;
   begin
      Result := Corrupt;
      if Address = 0 or else Address >= V.Blocks then return; end if;
      Load_Group (Number);
      if Result /= Success then return; end if;
      declare Group : Group_State renames Groups (Number);
      begin
         if not Data_Block (Group, Address) or else not Bit (Images (Group.Block_Map).Data, Address - Group.First) then
            Result := Corrupt;
         end if;
      end;
   end Verify_Block;

   function Candidate (Number : U64; Inodes : Boolean) return Boolean is
      Position : constant Natural := Descriptor_Offset (Number);
   begin
      if Groups (Number).Block_Map /= 0 then
         return (if Inodes then Groups (Number).Inodes_Free else Groups (Number).Blocks_Free) /= 0;
      end if;
      return Loaded_Groups < Max_Active_Groups and then (LE (Descriptor_Table, Position + 18, 2) and 3) = 0 and then
        LE (Descriptor_Table, Position + (if Inodes then 14 else 12), 2) /= 0;
   end Candidate;

   procedure Allocate_Block (Preferred, Adjacent : U64; Address : out U64) is
      Number, Index : U64;
   begin
      Address := 0;
      Result := No_Space;
      if Free_Blocks = 0 then return; end if;
      for Displacement in 0 .. Group_Count - 1 loop
         Number := (Preferred + Displacement) mod Group_Count;
         if Candidate (Number, False) then
            Load_Group (Number);
            if Result /= Success then return; end if;
            declare Group : Group_State renames Groups (Number);
               Map : Image renames Images (Group.Block_Map).Data;
            begin
               if Adjacent /= 0 and then Data_Block (Group, Adjacent) and then not Bit (Map, Adjacent - Group.First) then
                  Index := Adjacent - Group.First;
               else
                  Index := First_Free (Map, Group.Data_First - Group.First, Group.Stop - Group.First);
               end if;
               Address := Group.First + Index;
               if not Data_Block (Group, Address) then Result := Corrupt; return; end if;
               Set_Bit (Map, Index, True);
               Group.Blocks_Free := Group.Blocks_Free - 1;
               Free_Blocks := Free_Blocks - 1;
               return;
            end;
         end if;
      end loop;
   end Allocate_Block;

   procedure Decode_Blocks (Old_Inode : Inode_Data; Use_Extents : Boolean; Blocks_Before : Natural;
                            File_Blocks : out Block_Map) is
      Cursor : Natural := 0;
      Entries, Span, Position : Natural;
      Extent_Start : U64;
   begin
      File_Blocks := (others => 0);
      Result := Unsupported;
      if LE (Old_Inode, 28, 4) /= U64 (Blocks_Before) * (Size / 512) then return; end if;
      if Use_Extents then
         if LE (Old_Inode, 46, 2) /= 0 then return; end if;
         Entries := Natural (LE (Old_Inode, 42, 2));
         Result := Corrupt;
         if LE (Old_Inode, 40, 2) /= Extent_Magic or else LE (Old_Inode, 44, 2) /= Extent_Slots or else
           Entries > Extent_Slots then return; end if;
         for Entry_No in 1 .. Entries loop
            Position := 52 + (Entry_No - 1) * 12;
            Span := Natural (LE (Old_Inode, Position + 4, 2));
            Result := Unsupported;
            if LE (Old_Inode, Position, 4) /= U64 (Cursor) or else Span > Blocks_Before - Cursor then return; end if;
            Result := Corrupt;
            Extent_Start := LE (Old_Inode, Position + 8, 4) + LE (Old_Inode, Position + 6, 2) * 2 ** 32;
            if Span = 0 then return; end if;
            if Extent_Start = 0 or else Extent_Start >= V.Blocks or else U64 (Span) > V.Blocks - Extent_Start then return; end if;
            for Displacement in 0 .. Span - 1 loop
               File_Blocks (Cursor) := Extent_Start + U64 (Displacement);
               Cursor := Cursor + 1;
            end loop;
         end loop;
         if Cursor /= Blocks_Before then Result := Unsupported; return; end if;
      else
         if LE (Old_Inode, 88, 8) /= 0 or else LE (Old_Inode, 96, 4) /= 0 then return; end if;
         for Logical in 0 .. Direct_Blocks - 1 loop
            File_Blocks (Logical) := LE (Old_Inode, 40 + Logical * 4, 4);
            if Logical >= Blocks_Before and then File_Blocks (Logical) /= 0 then return; end if;
         end loop;
      end if;
      Result := Corrupt;
      for Logical in 0 .. Blocks_Before - 1 loop
         Verify_Block (File_Blocks (Logical));
         if Result /= Success then return; end if;
         for Earlier in 0 .. Logical - 1 loop
            if File_Blocks (Earlier) = File_Blocks (Logical) then Result := Corrupt; return; end if;
         end loop;
      end loop;
      Result := Success;
   end Decode_Blocks;

   procedure Encode_Blocks (Data : in out Bytes; Use_Extents : Boolean; Blocks_After : Natural;
                            File_Blocks : Block_Map) is
      Count, Cursor, First, Position : Natural := 0;
   begin
      Result := Success;
      if not Use_Extents then
         for Logical in 0 .. Blocks_After - 1 loop
            Put_LE (Data, 40 + Logical * 4, 4, File_Blocks (Logical));
         end loop;
         return;
      end if;
      Data (40 .. 99) := (others => 0);
      Put_LE (Data, 32, 4, Extent_Flag);
      Put_LE (Data, 40, 2, Extent_Magic);
      Put_LE (Data, 44, 2, Extent_Slots);
      while Cursor < Blocks_After loop
         if Count = Extent_Slots then Result := No_Space; return; end if;
         First := Cursor;
         Cursor := Cursor + 1;
         while Cursor < Blocks_After and then File_Blocks (Cursor) = File_Blocks (Cursor - 1) + 1 loop
            Cursor := Cursor + 1;
         end loop;
         Position := 52 + Count * 12;
         Put_LE (Data, Position, 4, U64 (First));
         Put_LE (Data, Position + 4, 2, U64 (Cursor - First));
         Put_LE (Data, Position + 6, 2, File_Blocks (First) / 2 ** 32);
         Put_LE (Data, Position + 8, 4, File_Blocks (First));
         Count := Count + 1;
      end loop;
      Put_LE (Data, 42, 2, U64 (Count));
   end Encode_Blocks;

   function Inode_Seed (Number : U64; Generation : Bytes) return U32 is
      Word : Bytes (0 .. 3);
   begin
      Put_LE (Word, 0, 4, Number);
      return Checksums.CRC32C (Generation, Checksums.CRC32C (Word, V.Checksum_Seed));
   end Inode_Seed;

   procedure Seal_Inode (Number : U64; Data : in out Bytes) is
      High_Checksum : constant Boolean := V.Inode_Size = 256 and then LE (Data, 128, 2) >= 4;
      Sum : U64;
   begin
      if not V.Metadata_Checksum then return; end if;
      Put_LE (Data, 124, 2, 0);
      if High_Checksum then Put_LE (Data, 130, 2, 0); end if;
      Sum := U64 (Checksums.CRC32C (Data, Inode_Seed (Number, Data (100 .. 103))));
      Put_LE (Data, 124, 2, Sum);
      if High_Checksum then Put_LE (Data, 130, 2, Sum / 65536); end if;
   end Seal_Inode;

   procedure Append_Directory_Block (Original : Inode_Data; Offset : U64) is
      Count : constant Natural := Natural (Parent.Length / Size);
      Uses_Extents : constant Boolean := LE (Original, 32, 4) = Extent_Flag;
      Blocks : Block_Map;
      Address : U64;
      Parent_Image : Image_Id;
      Position : constant Natural := Natural (Offset mod Size);
      Tail : constant Natural := (if V.Metadata_Checksum then Size - 12 else Size);
      Replacement : Bytes (0 .. Natural (V.Inode_Size) - 1) := Original (0 .. Natural (V.Inode_Size) - 1);
   begin
      Result := No_Space;
      if Count = Direct_Blocks or else Free_Blocks = 0 then return; end if;
      if LE (Original, 104, 4) /= 0 or else LE (Original, 108, 4) /= 0 or else LE (Original, 118, 2) /= 0 then
         Result := Unsupported;
         return;
      end if;
      Decode_Blocks (Original, Uses_Extents, Count, Blocks);
      if Result /= Success then return; end if;
      Allocate_Block ((Parent.Id - 1) / V.Inodes_Per_Group, Blocks (Count - 1) + 1, Address);
      if Result /= Success then return; end if;
      Blocks (Count) := Address;
      Encode_Blocks (Replacement, Uses_Extents, Count + 1, Blocks);
      if Result /= Success then return; end if;
      Parent_Image := Load (Offset / Size);
      if Result /= Success then return; end if;
      Dir_Image := Load (Address, Zero => True);
      if Result /= Success then return; end if;
      Put_LE (Replacement, 4, 4, Parent.Length + Size);
      Put_LE (Replacement, 28, 4, U64 (Count + 1) * (Size / 512));
      Seal_Inode (Parent.Id, Replacement);
      Images (Parent_Image).Data (Position .. Position + Replacement'Length - 1) := Replacement;
      Dir_Pos := 0;
      Add_At := 0;
      Insert_Size := Tail;
      if V.Metadata_Checksum then
         Put_LE (Images (Dir_Image).Data, Tail + 4, 2, 12);
         Put_LE (Images (Dir_Image).Data, Tail + 6, 2, 16#DE00#);
      end if;
      Directory_Grew := True;
   end Append_Directory_Block;

   procedure Directory_Edit is
      Data : Inode_Data;
      Offset : aliased U64;
      Contents : Image;
      Position, Prior, Record_Size, Name_Size, Min_Size : Natural;
      Tail : constant Natural := (if V.Metadata_Checksum then Size - 12 else Size);
      Entry_Id : U64;
      Total : Natural;
   begin
      Result := Invalid_Argument;
      if not Parent.Directory or else Name'Length not in 1 .. 255 or else Name in "." | ".." then return; end if;
      for Symbol of Name loop
         if Symbol in '/' | ASCII.NUL then return; end if;
      end loop;
      Result := Unsupported;
      if Parent.Id not in 1 .. V.Inodes or else Parent.Length not in Size .. Direct_Blocks * Size or else
        Parent.Length mod Size /= 0 then return; end if;
      Load_Group ((Parent.Id - 1) / V.Inodes_Per_Group);
      if Result /= Success then return; end if;
      Inode (V, Parent.Id, Data, Result, Offset'Access);
      if Result /= Success then return; end if;
      Result := Unsupported;
      if (LE (Data, 0, 2) and 16#F000#) /= 16#4000# or else
        (LE (Data, 32, 4) and not U64 (16#80000#)) /= 0 or else LE (Data, 4, 4) /= Parent.Length
      then return; end if;
      for Logical in 0 .. Parent.Length / Size - 1 loop
         Block (V, Data, Parent.Id, Logical, Physical, Result);
         if Result /= Success then return; end if;
         Verify_Block (Physical);
         if Result /= Success then return; end if;
         Read_File (V, Parent, Logical * Size, Contents, Total, Result);
         if Result /= Success then return; end if;
         Result := Corrupt;
         if Total /= Size then return; end if;
         Position := 0; Prior := 0;
         while Position < Tail loop
            if Tail - Position < 8 then return; end if;
            Entry_Id := LE (Contents, Position, 4);
            Record_Size := Natural (LE (Contents, Position + 4, 2));
            Name_Size := Natural (LE (Contents, Position + 6, 1));
            if Record_Size < 8 or else Record_Size mod 4 /= 0 or else Record_Size > Tail - Position or else
              Name_Size > Record_Size - 8 or else Entry_Id > V.Inodes then return; end if;
            Min_Size := (if Entry_Id = 0 then 0 else 8 + (Name_Size + 3) / 4 * 4);
            if Entry_Id /= 0 and then Name_Size = Name'Length and then Endian.Text (Contents, Position + 8, Name) then
               if Action = Create_File then Result := Already_Exists; return; end if;
               Dir_Image := Load (Physical);
               Dir_Pos := Position;
               Previous := Prior;
               Id := Entry_Id;
               return;
            elsif Action = Create_File and then Dir_Image = 0 and then Record_Size - Min_Size >= Wanted then
               Dir_Image := Load (Physical);
               if Result /= Success then return; end if;
               Dir_Pos := Position;
               Add_At := Position + Min_Size;
               Insert_Size := Record_Size - Min_Size;
               Result := Corrupt;
            end if;
            Prior := Position;
            Position := Position + Record_Size;
         end loop;
      end loop;
      if Dir_Image /= 0 then Result := Success;
      elsif Action = Create_File then Append_Directory_Block (Data, Offset);
      else Result := Not_Found; end if;
   end Directory_Edit;

   procedure Commit is
      Journal_Super, Header, Payload : Image;
      Journal_Position : array (Natural range 0 .. Max_Images + 3) of U64;
      Index_Address : array (1 .. 16) of U64;
      Index_Count : Natural := 0;
      Overflowed : Boolean := False;
      Sequence, Seed : U32;
      Feature, First, Limit, Journal_Length : U64;
      Position, Tag_Size : Natural;
      Checksummed, Wide : Boolean;
      Dirty : Bytes (0 .. 1023) := Super;
      Journal_Group : Group_State renames Groups (0);

      function Journal_Block (Address : U64) return Boolean is
        (Data_Block (Journal_Group, Address) and then Bit (Images (Journal_Group.Block_Map).Data, Address));

      procedure Remember (Address : U64) is
      begin
         for Index in 1 .. Index_Count loop
            if Index_Address (Index) = Address then return; end if;
         end loop;
         if Index_Count = Index_Address'Length then Overflowed := True; return; end if;
         Index_Count := Index_Count + 1;
         Index_Address (Index_Count) := Address;
      end Remember;

      procedure Write_Image (Address : U64; Data : Image) is
      begin
         Storage.Write (V.Disk, Address * Size, Data, Result);
      end Write_Image;

      procedure Seal_Super is
      begin
         if Checksummed then
            Put_BE (Journal_Super, 252, 4, 0);
            Put_BE (Journal_Super, 252, 4, U64 (Checksums.CRC32C (Journal_Super (0 .. 1023))));
         end if;
      end Seal_Super;
   begin
      Inode (V, Journal_Id, Journal_Inode, Result);
      if Result /= Success then return; end if;
      Journal_Length := LE (Journal_Inode, 4, 4) / Size;
      Result := Unsupported;
      if Journal_Length < 2 or else Journal_Length > Max_Journal_Blocks or else
        LE (Journal_Inode, 4, 4) mod Size /= 0 or else LE (Journal_Inode, 108, 4) /= 0 or else
        (LE (Journal_Inode, 0, 2) and 16#F000#) /= 16#8000# then return; end if;
      Block (V, Journal_Inode, Journal_Id, 0, Journal_Position (0), Result, Remember'Access);
      if Result /= Success then return; end if;
      if Journal_Position (0) >= Journal_Group.Stop then Result := Unsupported; return; end if;
      if not Journal_Block (Journal_Position (0)) then Result := Corrupt; return; end if;
      Storage.Read (V.Disk, Journal_Position (0) * Size, Journal_Super, Result);
      if Result /= Success then return; end if;
      Feature := BE (Journal_Super, 40, 4);
      First := BE (Journal_Super, 20, 4);
      Limit := BE (Journal_Super, 16, 4);
      Result := Unsupported;
      if BE (Journal_Super, 0, 4) /= Journal_Magic or else BE (Journal_Super, 4, 4) /= 4 or else
        BE (Journal_Super, 12, 4) /= Size or else Limit /= Journal_Length or else First = 0 or else
        First + U64 (Used) + 2 >= Limit or else BE (Journal_Super, 28, 4) /= 0 or else
        BE (Journal_Super, 32, 4) /= 0 or else BE (Journal_Super, 36, 4) /= 0 or else
        (Feature and not U64 (16#13#)) /= 0 or else BE (Journal_Super, 44, 4) /= 0 or else
        BE (Journal_Super, 64, 4) /= 1 or else Journal_Super (48 .. 63) /= Super (104 .. 119) then return; end if;
      Checksummed := (Feature and 16#10#) /= 0;
      Wide := (Feature and 2) /= 0;
      Sequence := U32 (BE (Journal_Super, 24, 4));
      Seed := Checksums.CRC32C (Journal_Super (48 .. 63));
      if Checksummed then
         Payload := Journal_Super;
         Seal_Super;
         if Journal_Super (80) /= 4 or else Journal_Super /= Payload then Result := Corrupt; return; end if;
      end if;
      if V.Kind = EXT4 and then not Checksummed then
         Checksummed := True;
         Wide := True;
         Put_BE (Journal_Super, 40, 4, Feature or 16#12#);
         Journal_Super (80) := 4;
      end if;
      Tag_Size := (if Checksummed then 16 elsif Wide then 12 else 8);
      for Logical in 0 .. Limit - 1 loop
         Block (V, Journal_Inode, Journal_Id, Logical, Physical, Result, Remember'Access);
         if Result /= Success then return; end if;
         if Physical >= Journal_Group.Stop then Result := Unsupported; return; end if;
         Result := Corrupt;
         if not Journal_Block (Physical) then return; end if;
         for Edited in 1 .. Used loop
            if Physical = Images (Edited).Address then return; end if;
         end loop;
         if Logical in First .. First + U64 (Used) + 2 then
            Journal_Position (Natural (Logical - First) + 1) := Physical;
         end if;
      end loop;
      if Overflowed then Result := Unsupported; return; end if;
      for Index in 1 .. Index_Count loop
         if Index_Address (Index) >= Journal_Group.Stop then Result := Unsupported; return; end if;
         if not Journal_Block (Index_Address (Index)) then return; end if;
         for Edited in 1 .. Used loop
            if Index_Address (Index) = Images (Edited).Address then return; end if;
         end loop;
      end loop;
      for Slot in 1 .. Used + 3 loop
         for Earlier in 0 .. Slot - 1 loop
            if Journal_Position (Slot) = Journal_Position (Earlier) then return; end if;
         end loop;
      end loop;

      V.Write_Fault := True;
      Header := (others => 0);
      Put_BE (Header, 0, 4, Journal_Magic);
      Put_BE (Header, 4, 4, 1);
      Put_BE (Header, 8, 4, U64 (Sequence));
      Position := 12;
      for Edited in 1 .. Used loop
         Payload := Images (Edited).Data;
         declare
            Escaped : constant Boolean := BE (Payload, 0, 4) = Journal_Magic;
            Flags : constant U64 := (if Escaped then 1 else 0) + (if Edited = 1 then 0 else 2) +
              (if Edited = Used then 8 else 0);
         begin
            if Escaped then Put_BE (Payload, 0, 4, 0); end if;
            Put_BE (Header, Position, 4, Images (Edited).Address);
            if Checksummed then
               Put_BE (Header, Position + 4, 4, Flags);
               Put_BE (Header, Position + 12, 4, U64 (Checksums.CRC32C (Payload,
                       Checksums.CRC32C (Header (8 .. 11), Seed))));
            else Put_BE (Header, Position + 6, 2, Flags); end if;
         end;
         Position := Position + Tag_Size;
         if Edited = 1 then Header (Position .. Position + 15) := Journal_Super (48 .. 63); Position := Position + 16; end if;
         Write_Image (Journal_Position (Edited + 1), Payload);
         if Result /= Success then return; end if;
      end loop;
      if Checksummed then Put_BE (Header, Size - 4, 4, U64 (Checksums.CRC32C (Header, Seed))); end if;
      Write_Image (Journal_Position (1), Header);
      if Result /= Success then return; end if;
      Payload := (others => 0);
      for Slot in Used + 2 .. Used + 3 loop
         Write_Image (Journal_Position (Slot), Payload);
         if Result /= Success then return; end if;
      end loop;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Put_LE (Dirty, 96, 4, V.Features or 4);
      if V.Metadata_Checksum then Put_LE (Dirty, 1020, 4, U64 (Checksums.CRC32C (Dirty (0 .. 1019)))); end if;
      Storage.Write (V.Disk, 1024, Dirty, Result);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Put_BE (Journal_Super, 28, 4, First);
      Seal_Super;
      Write_Image (Journal_Position (0), Journal_Super);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Header := (others => 0);
      Put_BE (Header, 0, 4, Journal_Magic);
      Put_BE (Header, 4, 4, 2);
      Put_BE (Header, 8, 4, U64 (Sequence));
      if Checksummed then Put_BE (Header, 16, 4, U64 (Checksums.CRC32C (Header, Seed))); end if;
      Write_Image (Journal_Position (Used + 2), Header);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;

      Payload := Images (1).Data;
      Put_LE (Payload, 1024 + 96, 4, V.Features or 4);
      if V.Metadata_Checksum then
         Put_LE (Payload, 1024 + 1020, 4, U64 (Checksums.CRC32C (Payload (1024 .. 1024 + 1019))));
      end if;
      Write_Image (0, Payload);
      if Result /= Success then return; end if;
      for Edited in 2 .. Used loop
         Write_Image (Images (Edited).Address, Images (Edited).Data);
         if Result /= Success then return; end if;
      end loop;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Put_BE (Journal_Super, 24, 4, U64 (Sequence + 1));
      Put_BE (Journal_Super, 28, 4, 0);
      Seal_Super;
      Write_Image (Journal_Position (0), Journal_Super);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result /= Success then return; end if;
      Storage.Write (V.Disk, 1024, Images (1).Data (1024 .. 2047), Result);
      if Result /= Success then return; end if;
      V.Disk.Flush (Result);
      if Result = Success then V.Write_Fault := False; end if;
   end Commit;

   procedure Bitmap_Checksums (Number : U64; Check : Boolean) is
      Position : constant Natural := Descriptor_Offset (Number);
      Desc : Bytes renames Descriptor_Table (Position .. Position + Natural (V.Descriptor_Size) - 1);
      Group : Group_State renames Groups (Number);
      procedure Update (Map : Image_Id; Count : U64; Low, High : Natural) is
         Actual : constant U64 := U64 (Checksums.CRC32C (Images (Map).Data (0 .. Natural (Count / 8) - 1),
                                                        V.Checksum_Seed));
         Expected : constant U64 := LE (Desc, Low, 2) +
           (if V.Descriptor_Size = 64 then LE (Desc, High, 2) * 65536 else 0);
      begin
         if Check then
            if Expected /= (if V.Descriptor_Size = 64 then Actual else Actual mod 65536) then Result := Corrupt; end if;
         else
            Put_LE (Desc, Low, 2, Actual);
            if V.Descriptor_Size = 64 then Put_LE (Desc, High, 2, Actual / 65536); end if;
         end if;
      end Update;
   begin
      Update (Group.Block_Map, V.Per_Group, 24, 56);
      Update (Group.Inode_Map, V.Inodes_Per_Group, 26, 58);
   end Bitmap_Checksums;

begin
   Result := IO_Error;
   if V.Write_Fault then return; end if;
   Result := Permission_Denied;
   if not V.Data_Write then return; end if;
   Result := Unsupported;
   if V.Kind not in EXT3 | EXT4 or else V.Block_Size /= Size or else V.Descriptors /= Size or else
     V.Per_Group > Size * 8 or else V.Inodes_Per_Group > Size * 8 or else V.Inode_Size not in 128 | 256 or else
     V.Per_Group mod 8 /= 0 or else V.Inodes_Per_Group mod 8 /= 0 or else (V.Features and 2) = 0 then return; end if;
   Group_Count := (V.Blocks - 1) / V.Per_Group + 1;
   if V.Inodes mod V.Inodes_Per_Group /= 0 or else
     V.Inodes / V.Inodes_Per_Group /= Group_Count or else Group_Count > Size / V.Descriptor_Size then return; end if;
   if Group_Count > 1 and then (V.Features and 16#200#) /= 0 then return; end if;
   if Load (0) /= 1 then return; end if;
   Super := Images (1).Data (1024 .. 2047);
   Result := Unsupported;
   if LE (Super, 20, 4) /= 0 or else LE (Super, 58, 2) /= 1 or else LE (Super, 96, 4) /= V.Features or else
     (LE (Super, 92, 4) and not U64 (16#103C#)) /= 0 or else (LE (Super, 92, 4) and 4) = 0 or else
     LE (Super, 228, 4) /= 0 or else LE (Super, 232, 4) /= 0 or else LE (Super, 208, 8) /= 0 or else
     LE (Super, 216, 8) /= 0 or else (LE (Super, 100, 4) and 16#10#) /= 0 then return; end if;
   Journal_Id := LE (Super, 224, 4);
   First_Inode := LE (Super, 84, 4);
   Reserved_GDT := LE (Super, 206, 2);
   Sparse_Super := (LE (Super, 100, 4) and 1) /= 0;
   if Journal_Id /= 8 or else First_Inode not in 11 .. V.Inodes_Per_Group then return; end if;
   Inode (V, 2, Old_Inode, Result);
   if Result /= Success then return; end if;
   if Load (1) /= 2 then return; end if;
   Load_Group (0);
   if Result /= Success then return; end if;
   Free_Blocks := LE (Super, 12, 4);
   Free_Inodes := LE (Super, 16, 4);
   Result := Corrupt;
   if LE (Super, 344, 4) /= 0 or else Free_Blocks > V.Blocks or else Free_Inodes > V.Inodes then return; end if;
   declare
      Listed_Blocks, Listed_Inodes : U64 := 0;
   begin
      for Number in 0 .. Group_Count - 1 loop
         Listed_Blocks := Listed_Blocks + LE (Descriptor_Table, Descriptor_Offset (Number) + 12, 2);
         Listed_Inodes := Listed_Inodes + LE (Descriptor_Table, Descriptor_Offset (Number) + 14, 2);
      end loop;
      if Listed_Blocks /= Free_Blocks or else Listed_Inodes /= Free_Inodes then return; end if;
   end;

   if Action /= Grow_File then
      Wanted := 8 + (Name'Length + 3) / 4 * 4;
      Directory_Edit;
      if Result /= Success then return; end if;
   else Id := Item.Id; end if;
   if Action = Create_File then
      Result := No_Space;
      if Free_Inodes = 0 then return; end if;
      for Displacement in 0 .. Group_Count - 1 loop
         Inode_Group := ((Parent.Id - 1) / V.Inodes_Per_Group + Displacement) mod Group_Count;
         if Candidate (Inode_Group, True) then
            Load_Group (Inode_Group);
            if Result /= Success then return; end if;
            Inode_Index := First_Free (Images (Groups (Inode_Group).Inode_Map).Data,
                                     (if Inode_Group = 0 then First_Inode - 1 else 0), V.Inodes_Per_Group);
            if Inode_Index = V.Inodes_Per_Group then Result := Corrupt; return; end if;
            exit;
         end if;
      end loop;
      if Result /= Success then return; end if;
      Id := Inode_Group * V.Inodes_Per_Group + Inode_Index + 1;
      Offset := Groups (Inode_Group).Table * Size + Inode_Index * V.Inode_Size;
      Old_Length := 0;
      Use_Extents := V.Kind = EXT4 and then (V.Features and 16#40#) /= 0;
   else
      Result := Unsupported;
      if Id not in First_Inode .. V.Inodes then return; end if;
      Inode_Group := (Id - 1) / V.Inodes_Per_Group;
      Inode_Index := (Id - 1) mod V.Inodes_Per_Group;
      Load_Group (Inode_Group);
      if Result /= Success then return; end if;
      Result := Corrupt;
      if not Bit (Images (Groups (Inode_Group).Inode_Map).Data, Inode_Index) then return; end if;
      Inode (V, Id, Old_Inode, Result, Offset'Access);
      if Result /= Success then return; end if;
      Result := Unsupported;
      if (LE (Old_Inode, 0, 2) and 16#F002#) /= 16#8002# or else LE (Old_Inode, 26, 2) /= 1 or else
        (LE (Old_Inode, 32, 4) and not U64 (Extent_Flag)) /= 0 or else LE (Old_Inode, 104, 4) /= 0 or else
        LE (Old_Inode, 108, 4) /= 0 or else LE (Old_Inode, 118, 2) /= 0 or else
        (V.Inode_Size = 256 and then LE (Old_Inode, 160, 4) /= 0) then return; end if;
      Use_Extents := LE (Old_Inode, 32, 4) = Extent_Flag;
      if Use_Extents and then (V.Kind /= EXT4 or else (V.Features and 16#40#) = 0) then return; end if;
      Old_Length := LE (Old_Inode, 4, 4);
      if Old_Length > Max_File_Length then return; end if;
   end if;
   Blocks_Before := Natural ((Old_Length + Size - 1) / Size);
   Blocks_After := Blocks_Before;
   if Action = Grow_File then
      Result := Invalid_Argument;
      if Length < Old_Length then return; end if;
      if Length = Old_Length then Result := Success; return; end if;
      Result := Unsupported;
      if Length > Max_File_Length then return; end if;
      Blocks_After := Natural ((Length + Size - 1) / Size);
      Result := No_Space;
      if U64 (Blocks_After - Blocks_Before) > Free_Blocks then return; end if;
   end if;
   Inode_Image := Load (Offset / Size);
   if Result /= Success then return; end if;
   Inode_Pos := Natural (Offset mod Size);

   if Action /= Create_File then
      Decode_Blocks (Old_Inode, Use_Extents, Blocks_Before, File_Blocks);
      if Result /= Success then return; end if;
   end if;
   declare
      Group : Group_State renames Groups (Inode_Group);
      Desc : Bytes renames Descriptor_Table (Descriptor_Offset (Inode_Group) ..
                    Descriptor_Offset (Inode_Group) + Natural (V.Descriptor_Size) - 1);
      Entry_Data : Bytes renames Images (Inode_Image).Data (Inode_Pos .. Inode_Pos + Natural (V.Inode_Size) - 1);
      New_Inode : Bytes (0 .. Natural (V.Inode_Size) - 1) := Entry_Data;
      Generation : constant U32 := U32 (LE (New_Inode, 100, 4)) + 1;
   begin
      case Action is
         when Create_File =>
            Set_Bit (Images (Group.Inode_Map).Data, Inode_Index, True);
            Group.Inodes_Free := Group.Inodes_Free - 1;
            Free_Inodes := Free_Inodes - 1;
            New_Inode := (others => 0);
            Put_LE (New_Inode, 0, 2, 16#81B6#);
            Put_LE (New_Inode, 26, 2, 1);
            Put_LE (New_Inode, 100, 4, U64 (Generation));
            Encode_Blocks (New_Inode, Use_Extents, Blocks_After, File_Blocks);
            if Result /= Success then return; end if;
            if V.Inode_Size = 256 then Put_LE (New_Inode, 128, 2, 32); end if;
            declare Unused_Count : constant U64 := LE (Desc, 28, 2);
            begin
               if V.Metadata_Checksum and then Unused_Count > V.Inodes_Per_Group - Inode_Index - 1 then
                  Put_LE (Desc, 28, 2, V.Inodes_Per_Group - Inode_Index - 1);
               end if;
            end;
         when Grow_File =>
            if Blocks_Before > 0 and then Old_Length mod Size /= 0 then
               Data_Image := Load (File_Blocks (Blocks_Before - 1));
               if Result /= Success then return; end if;
               Images (Data_Image).Data (Natural (Old_Length mod Size) .. Size - 1) := (others => 0);
            end if;
            for Logical in Blocks_Before .. Blocks_After - 1 loop
               Allocate_Block (Inode_Group, 0, Physical);
               if Result /= Success then return; end if;
               Data_Image := Load (Physical, Zero => True);
               if Result /= Success then return; end if;
               File_Blocks (Logical) := Physical;
            end loop;
            Encode_Blocks (New_Inode, Use_Extents, Blocks_After, File_Blocks);
            if Result /= Success then return; end if;
            Put_LE (New_Inode, 4, 4, Length);
            Put_LE (New_Inode, 28, 4, U64 (Blocks_After) * (Size / 512));
         when Remove_File =>
            Set_Bit (Images (Group.Inode_Map).Data, Inode_Index, False);
            Group.Inodes_Free := Group.Inodes_Free + 1;
            Free_Inodes := Free_Inodes + 1;
            for Logical in 0 .. Integer (Blocks_Before) - 1 loop
               declare
                  Address : constant U64 := File_Blocks (Logical);
                  Owner : Group_State renames Groups (Address / V.Per_Group);
               begin
                  Set_Bit (Images (Owner.Block_Map).Data, Address - Owner.First, False);
                  Owner.Blocks_Free := Owner.Blocks_Free + 1;
               end;
               Free_Blocks := Free_Blocks + 1;
            end loop;
            New_Inode := (others => 0);
            Put_LE (New_Inode, 20, 4, U64'Max (Fallback_Deletion_Time, LE (Old_Inode, 12, 4)));
            Put_LE (New_Inode, 100, 4, U64 (Generation));
      end case;
      Seal_Inode (Id, New_Inode);
      Entry_Data := New_Inode;
   end;

   if Dir_Image /= 0 then
      declare
         Data : Image renames Images (Dir_Image).Data;
         Tail : constant Natural := Size - 12;
      begin
         if Action = Create_File then
            if Add_At > Dir_Pos then Put_LE (Data, Dir_Pos + 4, 2, U64 (Add_At - Dir_Pos)); end if;
            Data (Add_At .. Add_At + Insert_Size - 1) := (others => 0);
            Put_LE (Data, Add_At, 4, Id);
            Put_LE (Data, Add_At + 4, 2, U64 (Insert_Size));
            Data (Add_At + 6) := U8 (Name'Length);
            Data (Add_At + 7) := 1;
            for Index in Name'Range loop Data (Add_At + 8 + Index - Name'First) := Character'Pos (Name (Index)); end loop;
         elsif Dir_Pos = 0 then Put_LE (Data, 0, 4, 0);
         else Put_LE (Data, Previous + 4, 2, LE (Data, Previous + 4, 2) + LE (Data, Dir_Pos + 4, 2)); end if;
         if V.Metadata_Checksum then
            Inode (V, Parent.Id, Old_Inode, Result);
            if Result /= Success then return; end if;
            Put_LE (Data, Tail + 8, 4, U64 (Checksums.CRC32C (Data (0 .. Tail - 1),
                    Inode_Seed (Parent.Id, Old_Inode (100 .. 103)))));
         end if;
      end;
   end if;
   Result := Corrupt;
   if Free_Blocks > V.Blocks or else Free_Inodes > V.Inodes then return; end if;
   for Number in 0 .. Group_Count - 1 loop
      declare
         Group : Group_State renames Groups (Number);
         Position : constant Natural := Descriptor_Offset (Number);
         Desc : Bytes renames Descriptor_Table (Position .. Position + Natural (V.Descriptor_Size) - 1);
         Encoded : Bytes (0 .. 3);
      begin
         if Group.Block_Map /= 0 then
            if Group.Blocks_Free > Group.Stop - Group.First or else Group.Inodes_Free > V.Inodes_Per_Group then return; end if;
            Put_LE (Desc, 12, 2, Group.Blocks_Free);
            Put_LE (Desc, 14, 2, Group.Inodes_Free);
            if V.Metadata_Checksum then
               Bitmap_Checksums (Number, False);
               Put_LE (Encoded, 0, 4, Number);
               Put_LE (Desc, 30, 2, 0);
               Put_LE (Desc, 30, 2, U64 (Checksums.CRC32C (Desc, Checksums.CRC32C (Encoded, V.Checksum_Seed))));
            end if;
         end if;
      end;
   end loop;
   Put_LE (Images (1).Data, 1024 + 12, 4, Free_Blocks);
   Put_LE (Images (1).Data, 1024 + 16, 4, Free_Inodes);
   if V.Metadata_Checksum then
      Put_LE (Images (1).Data, 1024 + 1020, 4, U64 (Checksums.CRC32C (Images (1).Data (1024 .. 1024 + 1019))));
   end if;
   Commit;
   if Result = Success then
      if Action = Grow_File then Item.Length := Length; end if;
      if Directory_Grew then Parent.Length := Parent.Length + Size; end if;
   end if;
end Edit;
