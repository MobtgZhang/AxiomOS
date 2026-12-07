with Ada.Text_IO;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.VMA;
with AxiomOS.Memory.Virtual;
package body Test_VMA is
   use AxiomOS;
   use AxiomOS.Memory.VMA;
   use type U64;

   procedure Run is
      Item : Table;
      S : Status;
      Last_User_Page : constant U64 := Memory.Virtual.Owner_Window - AxiomOS.Types.Page_Size;
      R_W : constant Memory.Virtual.Permissions :=
        (Readable => True, Writable => True, others => False);
      R_X : constant Memory.Virtual.Permissions :=
        (Readable => True, Executable => True, others => False);
   begin
      pragma Assert (Memory.Virtual.Valid_Range (Last_User_Page, AxiomOS.Types.Page_Size, True));
      pragma Assert (not Memory.Virtual.Valid_Range (Last_User_Page, 2 * AxiomOS.Types.Page_Size, True));
      pragma Assert (not Memory.Virtual.Valid_Range (Memory.Virtual.Owner_Window, AxiomOS.Types.Page_Size, True));
      Initialize (Item);
      pragma Assert (Areas (Item) = 0);

      --  Layout: [0x1000,0x3000) anon rw, [0x3000,0x4000) file r-x.
      Map (Item, 16#1000#, 16#2000#, R_W, Anonymous, 0, 0, S);
      pragma Assert (S = Success);
      Map (Item, 16#3000#, 16#1000#, R_X, File, 7, 16#5000#, S);
      pragma Assert (S = Success);
      pragma Assert (Areas (Item) = 2);

      --  Misaligned, empty and overlapping insertions are rejected.
      Map (Item, 16#800#, 16#1000#, R_W, Anonymous, 0, 0, S);
      pragma Assert (S = Invalid_Argument);
      Map (Item, 16#2000#, 16#1000#, R_W, Anonymous, 0, 0, S);
      pragma Assert (S = Already_Exists);
      pragma Assert (Areas (Item) = 2);

      --  Fault classification across the boundary.
      pragma Assert (Fault (Item, 16#1000#, False, False) = Success);
      pragma Assert (Fault (Item, 16#1FFF#, False, False) = Success);
      pragma Assert (Fault (Item, 16#4000#, False, False) = Not_Found);
      pragma Assert (Fault (Item, 16#2FFF#, False, True) =
                     Permission_Denied);
      pragma Assert (Fault (Item, 16#1FFF#, True, False) = Success);
      pragma Assert (Fault (Item, 16#3000#, False, True) = Success);
      pragma Assert (Fault (Item, 16#3000#, True, False) =
                     Permission_Denied);
      pragma Assert (Fault (Item, 16#3000#, False, False) = Success);

      --  A partial protection change splits the first area in two.
      Protect (Item, 16#1000#, 16#1000#,
                   (Readable => True, others => False), S);
      pragma Assert (S = Success and Areas (Item) = 3);
      pragma Assert (Fault (Item, 16#1000#, True, False) =
                     Permission_Denied);
      pragma Assert (Fault (Item, 16#2000#, True, False) = Success);

      --  Partial unmap: [0x1000,0x2800) removes the read-only piece and
      --  the head of the writable piece; its tail stays mapped.
      Unmap (Item, 16#1000#, 16#1800#, S);
      pragma Assert (S = Success and Areas (Item) = 2);
      pragma Assert (Fault (Item, 16#1000#, False, False) = Not_Found);
      pragma Assert (Fault (Item, 16#27FF#, False, False) = Not_Found);
      pragma Assert (Fault (Item, 16#2800#, False, False) = Success);
      pragma Assert (Fault (Item, 16#2FFF#, False, False) = Success);
      pragma Assert (Fault (Item, 16#3000#, False, False) = Success);

      --  A range reaching into unmapped space is refused.
      Unmap (Item, 16#2000#, 16#1000#, S);
      pragma Assert (S = Not_Found);

      --  The bounded table refuses growth once full.
      declare
         Fill : Natural := Areas (Item);
      begin
         for I in 1 .. Max_Areas loop
            exit when Fill = Max_Areas;
            Map (Item, U64 (16#4000# + I * 2) * 4096, 4096, R_W,
                     Anonymous, 0, 0, S);
            Fill := Areas (Item);
         end loop;
         pragma Assert (Fill = Max_Areas);
         Map (Item, 16#F000_0000#, 4096, R_W, Anonymous, 0, 0, S);
         pragma Assert (S = No_Space);
      end;
      Ada.Text_IO.Put_Line
        ("PASS VMA table: overlap, fault classes, split, partial unmap, bounds");
   end Run;
end Test_VMA;
