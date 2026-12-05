package AxiomOS.Storage.Ext with Preelaborate is
   procedure Mount (V : in out Volume; Result : out Status; Allow_Data_Write : Boolean);
   procedure Child (V : Volume; Parent : File_Object; Name : String;
                    Item : out File_Object; Result : out Status);
   procedure Read_File (V : Volume; Item : File_Object; Offset : U64;
                        Buffer : out Bytes; Count : out Natural; Result : out Status);
   Max_Planned_Transfer : constant := 4096;
   type Transfer_Span is record
      Disk_Offset : U64 := 0;
      Length : Natural := 0;
      Hole : Boolean := False;
   end record;
   type Transfer_Spans is array (Positive range 1 .. 1 + Max_Planned_Transfer / 1024) of Transfer_Span;
   type Transfer_Plan is record
      Spans : Transfer_Spans;
      Count : Natural := 0;
   end record;
   procedure Plan_Read (V : Volume; Item : File_Object; Offset : U64;
                        Length : Natural; Plan : out Transfer_Plan; Result : out Status);
   procedure Plan_Write (V : Volume; Item : File_Object; Offset : U64;
                         Length : Natural; Plan : out Transfer_Plan; Result : out Status);
   procedure Write_File (V : Volume; Item : File_Object; Offset : U64;
                         Buffer : Bytes; Count : out Natural; Result : out Status);
   procedure Create (V : in out Volume; Parent : in out File_Object; Name : String; Result : out Status);
   procedure Grow (V : in out Volume; Item : in out File_Object; Length : U64; Result : out Status);
   procedure Remove (V : in out Volume; Parent : File_Object; Name : String; Result : out Status);
end AxiomOS.Storage.Ext;
