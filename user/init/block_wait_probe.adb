with Sysapi; use Sysapi;
with System.Storage_Elements;
package body Block_Wait_Probe is
   use type Word;
   procedure Finish (Code : Word) with No_Return;
   procedure Finish (Code : Word) is
      Ignored : constant Word := Call (0, Code, 0, 0);
      pragma Unreferenced (Ignored);
   begin
      loop null; end loop;
   end Finish;

   function Open_File return Word is
      Path : aliased constant String := "/etc/block-wait";
   begin
      return Call (3, Word (System.Storage_Elements.To_Integer (Path'Address)), Path'Length, 1);
   end Open_File;

   function Check_Read_At (File, Offset : Word) return Word is
      Buffer : aliased String (1 .. 1024) with Volatile;
      Address : constant Word := Word (System.Storage_Elements.To_Integer (Buffer'Address));
   begin
      if File >= 2 ** 63 then return 1; end if;
      if Call (14, File, Offset, 0) /= Offset then return 2; end if;
      if Call (1, File, Address, Buffer'Length) /= Buffer'Length then return 3; end if;
      for Index in Buffer'Range loop
         if Buffer (Index) /= (if Offset = 3072 or else Index = Buffer'First then '.' else '+') then return 4; end if;
      end loop;
      if Call (14, File, 0, 1) /= Offset + Buffer'Length then return 5; end if;
      if Call (4, File, 0, 0) /= 0 then return 6; end if;
      return 0;
   end Check_Read_At;

   function Check_Read (File : Word) return Word is (Check_Read_At (File, 4095));

   procedure Main (Peer : Word) is
      Result : constant Word := Check_Read_At (Open_File, (if Peer = 0 then 4095 else 3072));
   begin
      if Result /= 0 then Finish (Result); end if;
      if Peer /= 0 then
         declare
            Start : constant Word := Call (11, 0, 0, 0);
         begin
            while Call (11, 0, 0, 0) - Start < 100_000 loop null; end loop;
         end;
      end if;
      Finish (0);
   end Main;
end Block_Wait_Probe;
