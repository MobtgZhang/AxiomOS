with Ada.Unchecked_Conversion;
with Sysapi;
with System;
package body Persist_Probe is
   use Sysapi;
   use type Word;
   function Pointer is new Ada.Unchecked_Conversion (System.Address, Word);
   Sector : aliased constant String (1 .. 512) := (others => 'W');

   procedure Main is
      Path : aliased constant String := "/etc/persist";
      Edit_Path : aliased constant String := "/etc/.syscall-probe";
      Saved : aliased constant String := "AxiomOS saved data";
      Initial : constant String (Saved'Range) := (others => '.');
      Buffer : aliased String (Saved'Range) with Volatile;
      Readback : aliased String (Sector'Range) with Volatile;
      Handle : Word;
      Offset : constant Word := 4090;
      Aligned_Offset : constant Word := 2048;
      End_Offset : constant Word := 8191;
      function Matches (Expected : String) return Boolean is
      begin
         for Index in Buffer'Range loop
            if Buffer (Index) /= Expected (Index) then return False; end if;
         end loop;
         return True;
      end Matches;
      procedure Exit_With (Code : Word) with No_Return;
      procedure Exit_With (Code : Word) is
         Ignored : constant Word := Call (0, Code, 0, 0);
         pragma Unreferenced (Ignored);
      begin
         loop null; end loop;
      end Exit_With;
      function Edit (Number : Word; Length : Word := 0) return Word is
        (Call (Number, Pointer (Edit_Path'Address), Edit_Path'Length, Length));
      function Open_Edit return Word is
        (Call (3, Pointer (Edit_Path'Address), Edit_Path'Length, 3));
      function Check_Edits return Boolean is
         Created : constant Word := Edit (21);
         File, Grown : Word;
         Length : Word := 128 * 1024;
         Position : Word;
      begin
         if Created = 0 - 11 then return True; end if;
         if Created /= 0 or else Edit (21) /= 0 - 5 then return False; end if;
         Grown := Edit (22, Length);
         if Grown = 0 - 11 then
            Length := 8193;
            Grown := Edit (22, Length);
         end if;
         if Grown /= 0 then return False; end if;
         Position := (if Length = 8193 then 4094 else Length - Buffer'Length);
         File := Open_Edit;
         if File >= 2 ** 63 or else Call (15, File, 0, 0) /= Length or else Edit (23) /= 0 - 7 or else
           Call (14, File, Position, 0) /= Position or else
           Call (1, File, Pointer (Buffer'Address), Buffer'Length) /= Buffer'Length or else
           not Matches ((Buffer'Range => Character'Val (0))) or else Call (4, File, 0, 0) /= 0 then return False; end if;
         return Edit (23) = 0 and then Open_Edit = 0 - 4;
      end Check_Edits;
   begin
      Handle := Call (3, Pointer (Path'Address), Path'Length, 3);
      if Handle >= 2 ** 63 or else Call (14, Handle, Offset, 0) /= Offset or else
        Call (1, Handle, Pointer (Buffer'Address), Buffer'Length) /= Buffer'Length then Exit_With (1); end if;
      if Matches (Initial) then
         if Call (14, Handle, Offset, 0) /= Offset then Exit_With (10); end if;
         if Call (2, Handle, Pointer (Saved'Address), Saved'Length) /= Saved'Length then Exit_With (11); end if;
         if Call (14, Handle, 0, 1) /= Offset + Saved'Length then Exit_With (12); end if;
         if Call (14, Handle, Offset, 0) /= Offset then Exit_With (13); end if;
         if Call (1, Handle, Pointer (Buffer'Address), Buffer'Length) /= Buffer'Length then Exit_With (14); end if;
         if not Matches (Saved) then Exit_With (15); end if;
         if Call (14, Handle, Aligned_Offset, 0) /= Aligned_Offset or else
           Call (2, Handle, Pointer (Sector'Address), Sector'Length) /= Sector'Length then Exit_With (7); end if;
      elsif not Matches (Saved) then Exit_With (3);
      end if;
      if Call (14, Handle, Aligned_Offset, 0) /= Aligned_Offset or else
        Call (1, Handle, Pointer (Readback'Address), Readback'Length) /= Readback'Length then Exit_With (8); end if;
      for Index in Readback'Range loop
         if Readback (Index) /= Sector (Index) then Exit_With (9); end if;
      end loop;
      if Call (14, Handle, End_Offset, 0) /= End_Offset or else
        Call (2, Handle, Pointer (Saved'Address), Saved'Length) < 2 ** 63 or else
        Call (14, Handle, 0, 1) /= End_Offset then Exit_With (5); end if;
      if Call (4, Handle, 0, 0) /= 0 then Exit_With (4); end if;
      if not Check_Edits then Exit_With (6); end if;
      Exit_With (0);
   end Main;
end Persist_Probe;
