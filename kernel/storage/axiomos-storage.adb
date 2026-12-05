package body AxiomOS.Storage is
   use type U64;
   procedure Read (Disk : Device; Offset : U64; Buffer : out Bytes; Result : out Status) is
   begin
      Buffer := (others => 0);
      Result := Invalid_Argument;
      if Disk.Read = null or else Offset > Disk.Length or else
        U64 (Buffer'Length) > Disk.Length - Offset or else
        Disk.Base > U64'Last - Offset then return; end if;
      Disk.Read (Disk.Base + Offset, Buffer, Result);
   end Read;
   procedure Write (Disk : Device; Offset : U64; Buffer : Bytes; Result : out Status) is
   begin
      Result := Permission_Denied;
      if Disk.Write = null or else Disk.Flush = null then return; end if;
      Result := Invalid_Argument;
      if not Fits (Disk.Base, Disk.Length) or else Offset > Disk.Length or else
        U64 (Buffer'Length) > Disk.Length - Offset or else Disk.Base > U64'Last - Offset
      then return; end if;
      Disk.Write (Disk.Base + Offset, Buffer, Result);
   end Write;
end AxiomOS.Storage;
