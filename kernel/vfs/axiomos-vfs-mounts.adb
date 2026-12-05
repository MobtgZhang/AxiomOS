with AxiomOS.VFS.Paths;
with AxiomOS.VFS.Tmpfs;
with AxiomOS.Storage.Volumes;
with AxiomOS.Storage.Ext;
package body AxiomOS.VFS.Mounts is
   use type U64, Storage.Format, Storage.Read_Operation, Storage.Write_Operation, Storage.Flush_Operation;
   function Prefix (Path, Parent : String) return Boolean is
     (Parent = "/" or else (Path'Length >= Parent'Length and then
      Path (Path'First .. Path'First + Parent'Length - 1) = Parent and then
      (Path'Length = Parent'Length or else Path (Path'First + Parent'Length) = '/')));
   function Resolve (FS : File_System; Canonical : String) return Mount_Id is
      Best : Mount_Id := 1;
   begin
      for I in FS.Mounts'Range loop
         if FS.Mounts (I).Active and then FS.Mounts (I).Path_Length > FS.Mounts (Best).Path_Length
           and then Prefix (Canonical, FS.Mounts (I).Path (1 .. FS.Mounts (I).Path_Length))
         then Best := I; end if;
      end loop;
      return Best;
   end Resolve;
   procedure Mount_Root (FS : in out File_System; Disk : Storage.Device; Result : out Status;
                         Allow_Data_Write : Boolean := False) is
      V : Storage.Volume;
   begin
      for N of FS.Nodes loop
         if N.Open_Count /= 0 then Result := Busy; return; end if;
      end loop;
      for I in 2 .. Max_Mounts loop
         if FS.Mounts (I).Active then Result := Busy; return; end if;
      end loop;
      Storage.Volumes.Mount (Disk, V, Result, Allow_Data_Write);
      if Result /= Success then return; end if;
      Tmpfs.Initialize (FS); FS.Root_Volume := V;
      FS.Mounts (1).Memory_Backed := False;
      FS.Nodes (1).Read_Only := True;
   end Mount_Root;
   procedure Install (FS : in out File_System; Path : String;
                      Memory_Backed : Boolean; V : Storage.Volume; Result : out Status) is
      Canonical : String (1 .. Max_Path);
      Length : Natural;
      Id : Node_Id;
      Slot : Natural := 0;
   begin
      Paths.Normalize (Path, Canonical, Length, Result);
      if Result /= Success then return; end if;
      if Length = 1 then Result := Invalid_Argument; return; end if;
      for M of FS.Mounts loop
         if M.Active and then Prefix (M.Path (1 .. M.Path_Length), Canonical (1 .. Length)) then
            Result := Busy; return;
         end if;
      end loop;
      for N of FS.Nodes loop
         if N.Kind /= Unused and then N.Open_Count /= 0 and then
           Prefix (N.Path (1 .. N.Path_Length), Canonical (1 .. Length)) then Result := Busy; return; end if;
      end loop;
      Lookup (FS, Canonical (1 .. Length), Id, Result);
      if Result /= Success then return; end if;
      if FS.Nodes (Id).Kind /= Directory then Result := Invalid_Argument; return; end if;
      for I in 2 .. Max_Mounts loop
         if not FS.Mounts (I).Active then Slot := I; exit; end if;
      end loop;
      if Slot = 0 then Result := No_Space; return; end if;
      -- A mounted root has its own node; the covered node survives unmount.
      for I in FS.Nodes'Range loop
         if FS.Nodes (I).Kind = Unused then
            FS.Mounts (Slot) := (True, Memory_Backed, Canonical, Length, V);
            FS.Nodes (I) := (others => <>);
            FS.Nodes (I).Kind := Directory; FS.Nodes (I).Mount := Slot;
            FS.Nodes (I).Path := Canonical; FS.Nodes (I).Path_Length := Length;
            FS.Nodes (I).Read_Only := not Memory_Backed;
            Result := Success; return;
         end if;
      end loop;
      Result := No_Space;
   end Install;
   procedure Mount_Disk (FS : in out File_System; Path : String;
                         Disk : Storage.Device; Result : out Status; Allow_Data_Write : Boolean := False) is
      use type Storage.Read_Operation;
      V : Storage.Volume;
      function Conflicts (Other : Storage.Volume) return Boolean is
        ((Allow_Data_Write or else Other.Data_Write) and then Other.Disk.Read = Disk.Read and then
         (if Other.Disk.Base <= Disk.Base then Disk.Base - Other.Disk.Base < Other.Disk.Length
          else Other.Disk.Base - Disk.Base < Disk.Length));
   begin
      Result := Busy;
      if not FS.Mounts (1).Memory_Backed and then Conflicts (FS.Root_Volume) then return; end if;
      for Slot in 2 .. Max_Mounts loop
         if FS.Mounts (Slot).Active and then not FS.Mounts (Slot).Memory_Backed and then
           Conflicts (FS.Mounts (Slot).Disk) then return; end if;
      end loop;
      Storage.Volumes.Mount (Disk, V, Result, Allow_Data_Write);
      if Result = Success then Install (FS, Path, False, V, Result); end if;
   end Mount_Disk;
   procedure Mount_Tmpfs (FS : in out File_System; Path : String; Result : out Status) is
      V : Storage.Volume;
   begin Install (FS, Path, True, V, Result); end Mount_Tmpfs;
   procedure Unmount (FS : in out File_System; Path : String; Result : out Status) is
      Canonical : String (1 .. Max_Path);
      Length : Natural;
      Slot : Mount_Id;
   begin
      Paths.Normalize (Path, Canonical, Length, Result);
      if Result /= Success then return; end if;
      Result := Invalid_Argument;
      if Length = 1 then return; end if;
      Slot := Resolve (FS, Canonical (1 .. Length));
      Result := Not_Found;
      if Slot = 1 or else FS.Mounts (Slot).Path_Length /= Length then return; end if;
      for I in FS.Mounts'Range loop
         if I /= Slot and then FS.Mounts (I).Active and then
           Prefix (FS.Mounts (I).Path (1 .. FS.Mounts (I).Path_Length), Canonical (1 .. Length)) then
            Result := Busy; return;
         end if;
      end loop;
      for N of FS.Nodes loop
         if N.Kind /= Unused and then N.Mount = Slot and then N.Open_Count /= 0 then Result := Busy; return; end if;
      end loop;
      for N of FS.Nodes loop
         if N.Kind /= Unused and then N.Mount = Slot then N := (others => <>); end if;
      end loop;
      FS.Mounts (Slot) := (others => <>); Result := Success;
   end Unmount;
   function Mounted_Volume (FS : File_System; Slot : Mount_Id) return Storage.Volume is
     (if Slot = 1 then FS.Root_Volume else FS.Mounts (Slot).Disk);

   function With_Transport (Disk : Storage.Volume; Transport : Storage.Device) return Storage.Volume is
      Working : Storage.Volume := Disk;
   begin
      if Working.Disk.Read /= null and then Transport.Read /= null then Working.Disk.Read := Transport.Read; end if;
      if Working.Disk.Write /= null and then Transport.Write /= null then Working.Disk.Write := Transport.Write; end if;
      if Working.Disk.Flush /= null and then Transport.Flush /= null then Working.Disk.Flush := Transport.Flush; end if;
      return Working;
   end With_Transport;

   procedure Lookup (FS : in out File_System; Path : String; Id : out Node_Id; Result : out Status;
                     Backend : Storage.Read_Operation := null; Reader : Storage.Read_Operation := null) is
      Item : Storage.File_Object;
      Canonical : String (1 .. Max_Path);
      Length, Skip : Natural;
      Slot : Mount_Id;
      Disk : Storage.Volume;
   begin
      Id := 0;
      Paths.Normalize (Path, Canonical, Length, Result);
      if Result /= Success then return; end if;
      Slot := Resolve (FS, Canonical (1 .. Length));
      Disk := Mounted_Volume (FS, Slot);
      if not FS.Mounts (Slot).Memory_Backed and then Disk.Write_Fault then
         Result := IO_Error;
         return;
      end if;
      for I in FS.Nodes'Range loop
         if FS.Nodes (I).Kind /= Unused and then FS.Nodes (I).Mount = Slot and then
           FS.Nodes (I).Path_Length = Length and then FS.Nodes (I).Path (1 .. Length) = Canonical (1 .. Length)
         then Id := I; Result := Success; return; end if;
      end loop;
      Result := Not_Found;
      if FS.Mounts (Slot).Memory_Backed then return; end if;
      Skip := (if Slot = 1 then 0 else FS.Mounts (Slot).Path_Length);
      if Backend /= null and then Disk.Disk.Read = Backend then
         if Reader = null then Result := Would_Block; return; end if;
         Disk.Disk.Read := Reader;
      end if;
      Storage.Volumes.Lookup (Disk, Canonical (Skip + 1 .. Length), Item, Result);
      if Result /= Success then return; end if;
      if Item.Length > U64 (Natural'Last) then Result := Unsupported; return; end if;
      for I in FS.Nodes'Range loop
         if FS.Nodes (I).Kind = Unused then
            FS.Nodes (I) := (others => <>);
            FS.Nodes (I).Kind := (if Item.Directory then Directory else Regular);
            FS.Nodes (I).Mount := Slot;
            FS.Nodes (I).Path := Canonical; FS.Nodes (I).Path_Length := Length;
            FS.Nodes (I).Length := Natural (Item.Length);
            FS.Nodes (I).Read_Only := Item.Directory or else not Disk.Data_Write;
            FS.Nodes (I).Backed := True;
            FS.Nodes (I).Object := Item; Id := I; Result := Success; return;
         end if;
      end loop;
      Result := No_Space;
   end Lookup;
   procedure Read (FS : File_System; Id : Node_Id; Offset : U64;
                   Buffer : out Bytes; Count : out Natural; Result : out Status;
                   Transport : Storage.Device := (others => <>)) is
   begin
      Buffer := (others => 0); Count := 0; Result := Bad_Handle;
      if Id = 0 or else FS.Nodes (Id).Kind /= Regular then return; end if;
      if FS.Nodes (Id).Backed then
         Storage.Volumes.Read_File (With_Transport (Mounted_Volume (FS, FS.Nodes (Id).Mount), Transport),
           FS.Nodes (Id).Object, Offset, Buffer, Count, Result);
      else Tmpfs.Read (FS, Id, Offset, Buffer, Count, Result); end if;
   end Read;
   function Uses_Device (FS : File_System; Id : Node_Id; Reader : Storage.Read_Operation) return Boolean is
     (Id /= 0 and then FS.Nodes (Id).Kind = Regular and then FS.Nodes (Id).Backed and then
      Reader /= null and then Mounted_Volume (FS, FS.Nodes (Id).Mount).Disk.Read = Reader);

   procedure Plan_EXT_Read (FS : File_System; Id : Node_Id; Offset : U64; Length : Natural;
                            Backend, Reader : Storage.Read_Operation; Plan : out Storage.Ext.Transfer_Plan;
                            Result : out Status) is
      Disk : Storage.Volume;
   begin
      Plan := (others => <>);
      Result := Unsupported;
      if Reader = null or else not Uses_Device (FS, Id, Backend) then return; end if;
      Disk := Mounted_Volume (FS, FS.Nodes (Id).Mount);
      if Disk.Kind not in Storage.EXT2 | Storage.EXT3 | Storage.EXT4 then return; end if;
      Disk.Disk.Read := Reader;
      Storage.Ext.Plan_Read (Disk, FS.Nodes (Id).Object, Offset, Length, Plan, Result);
   end Plan_EXT_Read;

   procedure Write (FS : in out File_System; Id : Node_Id; Offset : U64;
                    Buffer : Bytes; Count : out Natural; Result : out Status;
                    Transport : Storage.Device := (others => <>)) is
   begin
      Count := 0; Result := Bad_Handle;
      if Id = 0 or else FS.Nodes (Id).Kind /= Regular then return; end if;
      if FS.Nodes (Id).Backed then
         Storage.Volumes.Write_File (With_Transport (Mounted_Volume (FS, FS.Nodes (Id).Mount), Transport),
           FS.Nodes (Id).Object, Offset, Buffer, Count, Result);
      else Tmpfs.Write (FS, Id, Offset, Buffer, Count, Result); end if;
   end Write;

   procedure Edit_File (FS : in out File_System; Path : String; Action : File_Edit;
                        New_Length : U64; Result : out Status;
                        Backend : Storage.Device := (others => <>);
                        Transport : Storage.Device := (others => <>)) is
      use type Storage.Read_Operation, Storage.Write_Operation, Storage.Flush_Operation;
      Canonical : String (1 .. Max_Path);
      Length, Split, Skip : Natural;
      Slot : Mount_Id;
      Parent, Item : Storage.File_Object;

      procedure Apply (V : in out Storage.Volume) is
         Working : Storage.Volume := V;
      begin
         Result := IO_Error;
         if V.Write_Fault then return; end if;
         Result := Permission_Denied;
         if not V.Data_Write then return; end if;
         if Backend.Read /= null and then V.Disk.Read = Backend.Read and then
           V.Disk.Write = Backend.Write and then V.Disk.Flush = Backend.Flush then
            Result := Invalid_Argument;
            if Transport.Read = null or else Transport.Write = null or else Transport.Flush = null then return; end if;
            Working.Disk.Read := Transport.Read;
            Working.Disk.Write := Transport.Write;
            Working.Disk.Flush := Transport.Flush;
         end if;
         if Action /= Grow then
            Storage.Volumes.Lookup (Working, Canonical (Skip + 1 .. Natural'Max (Skip + 1, Split - 1)), Parent, Result);
            if Result /= Success then return; end if;
         end if;
         if Action /= Create then
            Storage.Volumes.Lookup (Working, Canonical (Skip + 1 .. Length), Item, Result);
            if Result /= Success then return; end if;
            Result := Invalid_Argument;
            if Item.Directory then return; end if;
            for Node of FS.Nodes loop
               if Node.Backed and then Node.Mount = Slot and then Node.Object.Id = Item.Id and then Node.Open_Count /= 0
               then Result := Busy; return; end if;
            end loop;
         end if;
         case Action is
            when Create => Storage.Ext.Create (Working, Parent, Canonical (Split + 1 .. Length), Result);
            when Grow => Storage.Ext.Grow (Working, Item, New_Length, Result);
            when Remove => Storage.Ext.Remove (Working, Parent, Canonical (Split + 1 .. Length), Result);
         end case;
         V.Write_Fault := Working.Write_Fault;
         if Result = Success then
            for Node of FS.Nodes loop
               if Node.Backed and then Node.Mount = Slot then
                  if Action = Create and then Node.Object.Id = Parent.Id then
                     Node.Object := Parent; Node.Length := Natural (Parent.Length);
                  elsif Action /= Create and then Node.Object.Id = Item.Id then
                     if Action = Grow then Node.Object := Item; Node.Length := Natural (Item.Length);
                     else Node := (others => <>); end if;
                  end if;
               end if;
            end loop;
         end if;
      end Apply;
   begin
      Paths.Normalize (Path, Canonical, Length, Result);
      if Result /= Success then return; end if;
      Slot := Resolve (FS, Canonical (1 .. Length));
      Skip := (if Slot = 1 then 0 else FS.Mounts (Slot).Path_Length);
      Result := Invalid_Argument;
      if Length <= Skip + 1 then return; end if;
      Result := Unsupported;
      if FS.Mounts (Slot).Memory_Backed then return; end if;
      Split := Length;
      while Canonical (Split) /= '/' loop Split := Split - 1; end loop;
      if Slot = 1 then Apply (FS.Root_Volume);
      else Apply (FS.Mounts (Slot).Disk); end if;
   end Edit_File;

   procedure Create_File (FS : in out File_System; Path : String; Result : out Status) is
   begin
      Edit_File (FS, Path, Create, 0, Result);
   end Create_File;

   procedure Grow_File (FS : in out File_System; Path : String; Length : U64; Result : out Status) is
   begin
      Edit_File (FS, Path, Grow, Length, Result);
   end Grow_File;

   procedure Remove_File (FS : in out File_System; Path : String; Result : out Status) is
   begin
      Edit_File (FS, Path, Remove, 0, Result);
   end Remove_File;
end AxiomOS.VFS.Mounts;
